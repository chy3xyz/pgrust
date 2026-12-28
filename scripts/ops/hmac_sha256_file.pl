#!/usr/bin/env perl
# Shared encrypt-then-MAC helper for passphrase-encrypted pgrust backups/WAL.
#
# Construction (documented in docs/runbooks/backup-restore-pitr.md):
#   key material = first line of --key-file (trailing CR/LF stripped) for
#                  --key-mode passphrase (default), or the raw file bytes for
#                  --key-mode raw (for example an unwrapped 32-byte DEK).
#   mac_key      = HMAC-SHA256(key=key material,
#                             msg="pgrust-encrypt-then-mac-v1")
#   message      = "pgrust-etm-v2\0" || uint64_be(len(context)) || context ||
#                  data_bytes
#   tag          = HMAC-SHA256(key=mac_key, msg=message), lowercase hex.
#
# --context-file reads the canonical manifest/metadata bytes (authenticated
# with the ciphertext); "-" reads stdin. The key value is never printed and is
# never accepted in argv. Output is the 64-hex tag unless --check HEX is used,
# in which case the tag is compared in constant time and the helper exits 0 on
# match and 1 on mismatch without printing anything.
use strict;
use warnings;
use Getopt::Long qw(GetOptionsFromArray);
use Digest::SHA qw(hmac_sha256 hmac_sha256_hex);
use Fcntl qw(O_RDONLY);

Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case bundling));

my ($key_file, $key_mode, $data_file, $context_file, $context_text, $check, $help);
$key_mode = 'passphrase';
my $ok = GetOptionsFromArray(
    \@ARGV,
    'key-file=s'      => \$key_file,
    'key-mode=s'      => \$key_mode,
    'data=s'          => \$data_file,
    'context-file=s'  => \$context_file,
    'context=s'       => \$context_text,
    'check=s'         => \$check,
    'help|h'          => \$help,
);
if ($help) {
    print <<'USAGE';
Usage: hmac_sha256_file.pl --key-file PATH [--key-mode passphrase|raw]
           --data PATH [--context-file PATH|- | --context STRING]
           [--check HEX]

Computes HMAC-SHA256 over the authenticated context and data bytes using a
key derived from the key file. Passphrases use the first line (CR/LF
stripped); raw mode uses the exact file bytes (for an unwrapped DEK).
Outputs lowercase hex, or with --check verifies constant-time and exits 0/1.
USAGE
    exit 0;
}
if (!$ok || @ARGV || !defined $key_file || !defined $data_file
    || $key_mode !~ /\A(?:passphrase|raw)\z/) {
    print STDERR "hmac_sha256_file.pl: invalid arguments (need --key-file PATH --data PATH and optional --key-mode/--context-file/--context/--check)\n";
    exit 2;
}
if (defined $context_file && defined $context_text) {
    print STDERR "hmac_sha256_file.pl: --context-file and --context are mutually exclusive\n";
    exit 2;
}
if (defined $check && $check !~ /\A[0-9a-fA-F]{64}\z/) {
    print STDERR "hmac_sha256_file.pl: --check expects 64 hex characters\n";
    exit 2;
}

sub fail {
    my ($msg) = @_;
    print STDERR "hmac_sha256_file.pl: $msg\n";
    exit 2;
}

sub read_key_file {
    my ($path, $mode) = @_;
    fail("key file is a symlink") if -l $path;
    fail("key file does not exist") unless -e $path;
    fail("key file is not a regular readable file") unless -f $path && -r $path;
    open(my $fh, '<:raw', $path) or fail("cannot open key file");
    my $material;
    if ($mode eq 'raw') {
        my $buf;
        while (1) {
            my $n = read($fh, $buf, 1024 * 1024);
            fail("failed to read key file") unless defined $n;
            last if $n == 0;
            $material .= $buf;
            fail("key file is too large for raw key mode") if length($material) > 1024 * 1024;
        }
    } else {
        my $line = <$fh>;
        $material = defined $line ? $line : '';
        $material =~ s/\r?\n\z//;
        fail("empty passphrase") if $material eq '';
    }
    close($fh) or fail("failed to close key file");
    fail("empty key material") if !defined($material) || $material eq '';
    return $material;
}

sub read_context {
    if (defined $context_text) {
        return $context_text;
    }
    return '' unless defined $context_file;
    my $fh;
    my $close_fh = 1;
    if ($context_file eq '-') {
        binmode(STDIN, ':raw');
        $fh = \*STDIN;
        $close_fh = 0;
    } else {
        fail("context file does not exist or is not readable") unless -e $context_file && -r $context_file && !-d $context_file;
        open($fh, '<:raw', $context_file) or fail("cannot open context file");
    }
    my $context = '';
    my $buf;
    while (1) {
        my $n = read($fh, $buf, 65536);
        fail("failed to read context") unless defined $n;
        last if $n == 0;
        $context .= $buf;
    }
    close($fh) or fail("failed to close context") if $close_fh;
    return $context;
}

my $material = read_key_file($key_file, $key_mode);
my $mac_key = hmac_sha256('pgrust-encrypt-then-mac-v1', $material);
my $context = read_context();

fail("data file does not exist") unless -e $data_file;
fail("data file is not a regular readable file") unless -f $data_file && -r $data_file;
open(my $dfh, '<:raw', $data_file) or fail("cannot open data file");

# Prefix is unambiguous: fixed domain, big-endian context length, context,
# then the streamed data bytes follow as the remainder of the HMAC message.
my $prefix = 'pgrust-etm-v2' . "\0" . pack('Q>', length($context)) . $context;
# Streaming HMAC-SHA256 (block size 64; derived mac_key is always 32 bytes).
my $ipad = $mac_key ^ ("\x36" x 64);
my $opad = $mac_key ^ ("\x5c" x 64);
my $inner = Digest::SHA->new(256);
$inner->add($ipad);
$inner->add($prefix);
my $buf;
while (1) {
    my $n = read($dfh, $buf, 1024 * 1024);
    fail("failed to read data file") unless defined $n;
    last if $n == 0;
    $inner->add($buf);
}
close($dfh) or fail("failed to close data file");
my $outer = Digest::SHA->new(256);
$outer->add($opad);
$outer->add($inner->digest);
my $tag = $outer->hexdigest;

if (defined $check) {
    my $expected = lc($check);
    my $diff = 0;
    for (my $i = 0; $i < 64; $i++) {
        $diff |= ord(substr($tag, $i, 1)) ^ ord(substr($expected, $i, 1));
    }
    exit($diff == 0 ? 0 : 1);
}

print $tag, "\n";
exit 0;
