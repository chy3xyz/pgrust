#!/usr/bin/env perl
# quorum_witness.pl — tiny disposable quorum voter/witness server for the
# experimental HA quorum+fencing characterization drill.
#
# This is a SINGLE-HOST SIMULATION helper, NOT a production consensus or
# fencing implementation. Each witness is an independent localhost TCP server
# backed by its own small state file (atomic rename on vote). It models three
# safety-relevant behaviours for the drill:
#   - monotonic vote term/epoch: a strictly higher term grants to a new holder;
#   - renewal: the same holder may renew the same term (lease TTL refresh);
#   - stale rejection: an older term, or a different holder at an already-voted
#     term, is refused with code=STALE_EPOCH.
# Witness availability is simulated by killing/restarting the process: state is
# persisted across restarts, and a killed witness simply refuses connections
# (UNAVAILABLE from the client's perspective). There is no network partition
# model, no Byzantine/Raft/Paxos consensus, no hard fencing/STONITH, and no
# multi-host durability claim.
#
# Protocol (one line request, one line response, then close):
#   PING
#     -> OK pong
#   STATUS
#     -> OK term=<n> holder=<name> lease_until_ms=<n>
#   VOTE <term> <candidate> <ttl_ms>
#     -> GRANTED term=<n> candidate=<name> renewal=<0|1>
#     -> REFUSED code=STALE_EPOCH term=<n> last_term=<n> holder=<name>
#     -> ERROR <reason>
#
# Usage:
#   quorum_witness.pl --listen-port PORT --state-file FILE
#       [--log FILE] [--ready-file FILE] [--listen-host 127.0.0.1]
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use IO::Socket::INET;
use Time::HiRes qw(time);

my $listen_host = '127.0.0.1';
my $listen_port = 0;
my $state_file = '';
my $log_path = '';
my $ready_file = '';
my $help = 0;

GetOptions(
    'listen-host=s' => \$listen_host,
    'listen-port=i' => \$listen_port,
    'state-file=s'  => \$state_file,
    'log=s'         => \$log_path,
    'ready-file=s'  => \$ready_file,
    'help|h'        => \$help,
) or die "quorum_witness.pl: invalid options (try --help)\n";

if ($help) {
    print <<'USAGE';
Usage: quorum_witness.pl --listen-port PORT --state-file FILE
       [--log FILE] [--ready-file FILE] [--listen-host 127.0.0.1]

Disposable single-host quorum witness: PING, STATUS, and
VOTE <term> <candidate> <ttl_ms>. Persists term/holder/lease in FILE with an
atomic rename. Refuses older terms or a different candidate at an already
voted term with code=STALE_EPOCH. Simulation only: not consensus, not
Byzantine/network-partition aware, not production fencing/quorum.
USAGE
    exit 0;
}

die "quorum_witness.pl: --listen-port is required\n" unless $listen_port;
die "quorum_witness.pl: --state-file is required\n" unless $state_file ne '';
die "quorum_witness.pl: --listen-port must be in 1..65535\n"
    if $listen_port < 1 || $listen_port > 65535;

my $log_fh;
if ($log_path ne '') {
    open(my $fh, '>>', $log_path)
        or die "quorum_witness.pl: cannot open log $log_path: $!\n";
    $log_fh = $fh;
    $log_fh->autoflush(1);
} else {
    $log_fh = \*STDERR;
}

sub now_ms {
    return int(time() * 1000);
}

sub log_event {
    my ($msg) = @_;
    my $t = sprintf('%.3f', time());
    print {$log_fh} "$t $msg\n";
}

my %state = (term => 0, holder => 'none', lease_until_ms => 0);

sub load_state {
    return unless -e $state_file;
    open(my $fh, '<', $state_file)
        or die "quorum_witness.pl: cannot read state $state_file: $!\n";
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ /^([a-z_]+)=(.*)$/) {
            $state{$1} = $2;
        }
    }
    close $fh;
    $state{term} = 0 + $state{term};
    $state{lease_until_ms} = 0 + $state{lease_until_ms};
}

sub save_state {
    my $tmp = "$state_file.tmp.$$";
    open(my $fh, '>', $tmp)
        or die "quorum_witness.pl: cannot write state $tmp: $!\n";
    print {$fh} "term=$state{term}\n";
    print {$fh} "holder=$state{holder}\n";
    print {$fh} "lease_until_ms=$state{lease_until_ms}\n";
    close $fh or die "quorum_witness.pl: cannot close state $tmp: $!\n";
    rename($tmp, $state_file)
        or die "quorum_witness.pl: cannot rename state $tmp: $!\n";
}

load_state();
save_state() unless -e $state_file;

my $listener;
my $deadline = time() + 2.0;
while (!($listener = IO::Socket::INET->new(
        LocalAddr => $listen_host,
        LocalPort => $listen_port,
        Proto     => 'tcp',
        Listen    => 16,
        ReuseAddr => 1))) {
    die "quorum_witness.pl: cannot listen on $listen_host:$listen_port: $!\n"
        if time() >= $deadline;
    select(undef, undef, undef, 0.05);
}

if ($ready_file ne '') {
    my $tmp = "$ready_file.tmp.$$";
    open(my $rfh, '>', $tmp)
        or die "quorum_witness.pl: cannot write ready file $tmp: $!\n";
    print {$rfh} "pid=$$ port=$listen_port\n";
    close $rfh or die "quorum_witness.pl: cannot close ready file $tmp: $!\n";
    rename($tmp, $ready_file)
        or die "quorum_witness.pl: cannot rename ready file $tmp: $!\n";
}
log_event("event=listening pid=$$ port=$listen_port term=$state{term} holder=$state{holder}");

$SIG{PIPE} = 'IGNORE';
my $term_signal = sub {
    my ($sig) = @_;
    log_event("event=terminate pid=$$ signal=$sig");
    eval { close($listener) } if $listener;
    exit 0;
};
$SIG{TERM} = sub { $term_signal->('TERM') };
$SIG{INT}  = sub { $term_signal->('INT') };

sub handle_request {
    my ($line) = @_;
    my @fields = split(/\s+/, $line);
    my $cmd = uc($fields[0] // '');
    if ($cmd eq 'PING') {
        return 'OK pong';
    }
    if ($cmd eq 'STATUS') {
        return "OK term=$state{term} holder=$state{holder} lease_until_ms=$state{lease_until_ms}";
    }
    if ($cmd eq 'VOTE') {
        if (@fields < 4) {
            return 'ERROR usage: VOTE <term> <candidate> <ttl_ms>';
        }
        my ($term, $candidate, $ttl) = @fields[1, 2, 3];
        if ($term !~ /^[0-9]+$/ || $ttl !~ /^[0-9]+$/
            || $candidate !~ /^[A-Za-z0-9_.-]+$/) {
            return 'ERROR invalid_vote_request';
        }
        $term += 0;
        $ttl += 0;
        my $now = now_ms();
        if ($term < $state{term}) {
            log_event("event=vote_deny term=$term candidate=$candidate code=STALE_EPOCH last_term=$state{term} holder=$state{holder}");
            return "REFUSED code=STALE_EPOCH term=$term last_term=$state{term} holder=$state{holder}";
        }
        if ($term == $state{term}) {
            if ($candidate eq $state{holder}) {
                $state{lease_until_ms} = $now + $ttl;
                save_state();
                log_event("event=vote_grant renewal=1 term=$term candidate=$candidate lease_until_ms=$state{lease_until_ms}");
                return "GRANTED term=$term candidate=$candidate renewal=1";
            }
            log_event("event=vote_deny term=$term candidate=$candidate code=STALE_EPOCH last_term=$state{term} holder=$state{holder}");
            return "REFUSED code=STALE_EPOCH term=$term last_term=$state{term} holder=$state{holder}";
        }
        $state{term} = $term;
        $state{holder} = $candidate;
        $state{lease_until_ms} = $now + $ttl;
        save_state();
        log_event("event=vote_grant renewal=0 term=$term candidate=$candidate lease_until_ms=$state{lease_until_ms}");
        return "GRANTED term=$term candidate=$candidate renewal=0";
    }
    return 'ERROR unknown_command';
}

while (1) {
    my $client = $listener->accept();
    next unless $client;
    my $line = <$client>;
    if (!defined $line) {
        close $client;
        next;
    }
    $line =~ s/\r?\n$//;
    my $response = handle_request($line);
    print {$client} "$response\n";
    close $client;
}
