#!/usr/bin/env perl
# tcp_partition_proxy.pl — disposable TCP proxy with deterministic freeze,
# drop, and per-direction delay for the synchronous-replication drill.
#
# Why Perl: the official postgres:18 drill container ships perl (core modules
# IO::Socket::INET, IO::Select, Time::HiRes, Getopt::Long) but no python3, and
# the drill runs with --network none. This proxy uses only core modules and
# needs no kernel privileges (no tc/netem/iptables). It forwards bytes
# unmodified (TLS stays end-to-end), logs only event/byte counters (never
# payloads), and can be frozen with SIGSTOP/SIGCONT or have active connections
# dropped/rejected with SIGUSR1 and resumed with SIGUSR2 to simulate a
# deterministic network partition between a standby walreceiver and the
# primary walsender.
#
# Usage:
#   tcp_partition_proxy.pl --listen-port PORT --target-port PORT
#       [--listen-host 127.0.0.1] [--target-host 127.0.0.1]
#       [--delay-ms N] [--log FILE] [--ready-file FILE]
#
# --delay-ms delays each forwarded chunk in each direction independently, so a
# round trip sees roughly two one-way delays plus local overhead.
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use IO::Socket::INET;
use Socket qw(SOL_SOCKET SO_LINGER);
use Time::HiRes qw(time);
use Errno qw(EAGAIN EWOULDBLOCK EINTR EPIPE ECONNRESET ECONNABORTED EADDRINUSE);

my $listen_host = '127.0.0.1';
my $listen_port = 0;
my $target_host = '127.0.0.1';
my $target_port = 0;
my $delay_ms = 0;
my $log_path = '';
my $ready_file = '';
my $help = 0;

GetOptions(
    'listen-host=s' => \$listen_host,
    'listen-port=i' => \$listen_port,
    'target-host=s' => \$target_host,
    'target-port=i' => \$target_port,
    'delay-ms=i'    => \$delay_ms,
    'log=s'         => \$log_path,
    'ready-file=s'  => \$ready_file,
    'help|h'        => \$help,
) or die "tcp_partition_proxy.pl: invalid options (try --help)\n";

if ($help) {
    print <<'USAGE';
Usage: tcp_partition_proxy.pl --listen-port PORT --target-port PORT
       [--listen-host 127.0.0.1] [--target-host 127.0.0.1]
       [--delay-ms N] [--log FILE] [--ready-file FILE]

Disposable TCP proxy for deterministic partition/delay drills. Sends bytes
unmodified; delays each forwarded chunk by --delay-ms in each direction.
Freeze with SIGSTOP/SIGCONT; drop active connections and reject new ones
with SIGUSR1; resume forwarding with SIGUSR2. Logs events and byte counters
only (never payload bytes).
USAGE
    exit 0;
}

die "tcp_partition_proxy.pl: --listen-port is required\n" unless $listen_port;
die "tcp_partition_proxy.pl: --target-port is required\n" unless $target_port;
die "tcp_partition_proxy.pl: ports must be in 1..65535\n"
    if $listen_port < 1 || $listen_port > 65535
    || $target_port < 1 || $target_port > 65535;
die "tcp_partition_proxy.pl: --delay-ms must be >= 0\n" if $delay_ms < 0;

my $delay = $delay_ms / 1000.0;
my $log_fh;
if ($log_path ne '') {
    open(my $fh, '>>', $log_path)
        or die "tcp_partition_proxy.pl: cannot open log $log_path: $!\n";
    $log_fh = $fh;
    $log_fh->autoflush(1);
} else {
    $log_fh = \*STDERR;
}

sub log_event {
    my ($msg) = @_;
    my $t = sprintf('%.3f', time());
    print {$log_fh} "$t $msg\n";
}

$SIG{PIPE} = 'IGNORE';

my @conns;
my $listener;
my $drop_mode = 0;

sub hard_close_conn {
    my ($c, $why) = @_;
    return if $c->{closed};
    $c->{closed} = 1;
    log_event("event=close id=$c->{id} why=$why c2t_bytes=$c->{total_c2t} t2c_bytes=$c->{total_t2c}");
    for my $s ($c->{client}, $c->{target}) {
        next unless $s;
        eval { setsockopt($s, SOL_SOCKET, SO_LINGER, pack('ii', 1, 0)) };
        eval { close($s) };
    }
}

$SIG{TERM} = sub {
    log_event("event=terminate pid=$$");
    for my $c (@conns) {
        hard_close_conn($c, 'terminate');
    }
    @conns = ();
    eval { close($listener) } if $listener;
    exit 0;
};
$SIG{INT} = $SIG{TERM};
# SIGUSR1: deterministic partition — close active connections and reject new
# ones while keeping the listener bound (so resume never needs a port rebind).
# SIGUSR2: resume forwarding new connections.
$SIG{USR1} = sub {
    $drop_mode = 1;
    log_event('event=partition_drop mode=drop active=' . scalar(@conns));
    for my $c (@conns) {
        hard_close_conn($c, 'partition_drop');
    }
    @conns = ();
};
$SIG{USR2} = sub {
    $drop_mode = 0;
    log_event('event=partition_resume mode=forward');
};

my $bind_deadline = time() + 2.0;
while (!($listener = IO::Socket::INET->new(
    LocalAddr => $listen_host,
    LocalPort => $listen_port,
    Proto     => 'tcp',
    Listen    => 64,
    ReuseAddr => 1,
    Blocking  => 0,
))) {
    my $err = $! + 0;
    last unless $err == EADDRINUSE && time() < $bind_deadline;
    select(undef, undef, undef, 0.05);
}
die "tcp_partition_proxy.pl: cannot listen on $listen_host:$listen_port: $!\n"
    unless $listener;

log_event("event=listening listen=$listen_host:$listen_port target=$target_host:$target_port delay_ms=$delay_ms pid=$$");

if ($ready_file ne '') {
    if (open(my $rfh, '>', "$ready_file.tmp")) {
        print {$rfh} "$$\n";
        close($rfh);
        rename("$ready_file.tmp", $ready_file)
            or log_event("event=ready_rename_failed file=$ready_file");
    } else {
        log_event("event=ready_write_failed file=$ready_file");
    }
}

my $MAX_PENDING = 8 * 1024 * 1024;
my $next_id = 0;
my %conn_by_fd;

sub close_conn {
    my ($c, $why) = @_;
    return if $c->{closed};
    $c->{closed} = 1;
    log_event("event=close id=$c->{id} why=$why c2t_bytes=$c->{total_c2t} t2c_bytes=$c->{total_t2c}");
    eval { close($c->{client}) } if $c->{client};
    eval { close($c->{target}) } if $c->{target};
}

sub mark_eof {
    my ($c, $role) = @_;
    if ($role eq 'client') {
        $c->{cread} = 0;
        $c->{c2t_done} = 1;
    } else {
        $c->{tread} = 0;
        $c->{t2c_done} = 1;
    }
}

sub eof_ready {
    my ($c) = @_;
    return $c->{c2t_done} && !@{$c->{c2t}} && !$c->{target_wshutdown};
}

sub eof_ready_client {
    my ($c) = @_;
    return $c->{t2c_done} && !@{$c->{t2c}} && !$c->{client_wshutdown};
}

while (1) {
    my $now = time();
    my %rf_roles;
    my %wf_roles;
    my ($rin, $win) = ('', '');

    vec($rin, fileno($listener), 1) = 1;
    $rf_roles{fileno($listener)} = ['listener'];

    my $wait = 0.05;
    for my $c (@conns) {
        if ($c->{cread} && $c->{c2t_bytes} < $MAX_PENDING) {
            my $fd = fileno($c->{client});
            vec($rin, $fd, 1) = 1;
            push @{$rf_roles{$fd} ||= []}, [$c, 'client'];
        }
        if ($c->{tread} && $c->{t2c_bytes} < $MAX_PENDING) {
            my $fd = fileno($c->{target});
            vec($rin, $fd, 1) = 1;
            push @{$rf_roles{$fd} ||= []}, [$c, 'target'];
        }
        if (@{$c->{c2t}} && !$c->{target_wshutdown}) {
            my $q = $c->{c2t};
            my $due = $q->[0]{due};
            if ($due <= $now) {
                my $fd = fileno($c->{target});
                vec($win, $fd, 1) = 1;
                push @{$wf_roles{$fd} ||= []}, [$c, 'client_to_target'];
            } elsif ($due - $now < $wait) {
                $wait = $due - $now;
            }
        }
        if (@{$c->{t2c}} && !$c->{client_wshutdown}) {
            my $q = $c->{t2c};
            my $due = $q->[0]{due};
            if ($due <= $now) {
                my $fd = fileno($c->{client});
                vec($win, $fd, 1) = 1;
                push @{$wf_roles{$fd} ||= []}, [$c, 'target_to_client'];
            } elsif ($due - $now < $wait) {
                $wait = $due - $now;
            }
        }
    }
    $wait = 0 if $wait < 0;

    my $rout = $rin;
    my $wout = $win;
    my $nfound = select($rout, $wout, undef, $wait);
    if ($nfound > 0) {
        if (vec($rout, fileno($listener), 1)) {
            while (my $cs = $listener->accept()) {
                $cs->blocking(0);
                my $peer = $cs->peerhost() // 'unknown';
                if ($drop_mode) {
                    eval { setsockopt($cs, SOL_SOCKET, SO_LINGER, pack('ii', 1, 0)) };
                    eval { close($cs) };
                    log_event("event=drop_reject peer=$peer");
                    next;
                }
                my $id = ++$next_id;
                my $ts = IO::Socket::INET->new(
                    PeerAddr => $target_host,
                    PeerPort => $target_port,
                    Proto    => 'tcp',
                    Timeout  => 5,
                );
                if (!$ts) {
                    log_event("event=connect_failed id=$id target=$target_host:$target_port errno=$!");
                    eval { close($cs) };
                    next;
                }
                $ts->blocking(0);
                my $c = {
                    id                => $id,
                    client            => $cs,
                    target            => $ts,
                    cread             => 1,
                    tread             => 1,
                    c2t               => [],
                    t2c               => [],
                    c2t_bytes         => 0,
                    t2c_bytes         => 0,
                    c2t_done          => 0,
                    t2c_done          => 0,
                    target_wshutdown  => 0,
                    client_wshutdown  => 0,
                    total_c2t         => 0,
                    total_t2c         => 0,
                    closed            => 0,
                };
                push @conns, $c;
                log_event("event=accept id=$id peer=$peer");
            }
        }
        for my $fd (keys %rf_roles) {
            next if $fd eq fileno($listener);
            next unless vec($rout, $fd, 1);
            for my $entry (@{$rf_roles{$fd}}) {
                my ($c, $role) = @$entry;
                next if $c->{closed};
                my $sock = $role eq 'client' ? $c->{client} : $c->{target};
                my $n = sysread($sock, my $buf, 65536);
                if (defined $n && $n > 0) {
                    my $q = $role eq 'client' ? $c->{c2t} : $c->{t2c};
                    push @$q, { due => time() + $delay, data => $buf };
                    if ($role eq 'client') {
                        $c->{c2t_bytes} += $n;
                    } else {
                        $c->{t2c_bytes} += $n;
                    }
                } elsif (defined $n && $n == 0) {
                    mark_eof($c, $role);
                } else {
                    my $err = $! + 0;
                    if (!($err == EAGAIN || $err == EWOULDBLOCK || $err == EINTR)) {
                        mark_eof($c, $role);
                    }
                }
            }
        }
        for my $fd (keys %wf_roles) {
            next unless vec($wout, $fd, 1);
            for my $entry (@{$wf_roles{$fd}}) {
                my ($c, $dir) = @$entry;
                next if $c->{closed};
                my ($q, $dest, $which) = $dir eq 'client_to_target'
                    ? ($c->{c2t}, $c->{target}, 'c2t')
                    : ($c->{t2c}, $c->{client}, 't2c');
                while (@$q && $q->[0]{due} <= time()) {
                    my $item = $q->[0];
                    my $written = syswrite($dest, $item->{data});
                    if (defined $written && $written > 0) {
                        if ($which eq 'c2t') {
                            $c->{c2t_bytes} -= $written;
                            $c->{total_c2t} += $written;
                        } else {
                            $c->{t2c_bytes} -= $written;
                            $c->{total_t2c} += $written;
                        }
                        if ($written < length($item->{data})) {
                            substr($item->{data}, 0, $written, '');
                            last;
                        }
                        shift @$q;
                    } elsif (defined $written && $written == 0) {
                        last;
                    } else {
                        my $err = $! + 0;
                        if ($err == EAGAIN || $err == EWOULDBLOCK || $err == EINTR) {
                            last;
                        }
                        close_conn($c, 'write_error');
                        last;
                    }
                }
            }
        }
    }

    # Half-close drained directions, then retire fully finished connections.
    my $now2 = time();
    for my $c (@conns) {
        next if $c->{closed};
        if (eof_ready($c)) {
            $c->{target_wshutdown} = 1;
            shutdown($c->{target}, 1) if $c->{target};
        }
        if (eof_ready_client($c)) {
            $c->{client_wshutdown} = 1;
            shutdown($c->{client}, 1) if $c->{client};
        }
        if (!$c->{cread} && !$c->{tread}
            && !@{$c->{c2t}} && !@{$c->{t2c}}) {
            close_conn($c, 'both_eof');
        }
    }
    @conns = grep { !$_->{closed} } @conns;
}
