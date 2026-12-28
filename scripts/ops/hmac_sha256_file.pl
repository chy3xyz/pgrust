#!/usr/bin/env perl
# Shared encrypt-then-MAC helper for passphrase-encrypted pgrust backups/WAL.
#
# Construction (documented in docs/runbooks/backup-restore-pitr.md):
#   key material = first line of --key-file (trailing CR/LF stripped) for
#                  --key-mode passphrase (default), or the raw file bytes for
#                  --key-mode raw (for example an unwrapped 32-byte DEK).
#   default (derived, W226 v2 compatibility):
#     mac_key    = HMAC-SHA256(key=key material,
#                              msg="pgrust-encrypt-then-mac-v1")
#     message    = "pgrust-etm-v2\0" || uint64_be(len(context)) || context ||
#                  data_bytes
#     tag        = HMAC-SHA256(key=mac_key, msg=message), lowercase hex.
#   with --mac-key-file PATH (W230 independent MAC key, v3):
#     independent MAC key bytes are read raw (no line stripping) from a
#     regular non-symlink file with owner-only permissions (no group/other
#     bits) and length >=32 bytes (<=1 MiB); empty/short/0644/symlink refused.
#     mac_key    = HMAC-SHA256(key=independent MAC key bytes,
#                              msg="pgrust-encrypt-then-mac-key-v2")
#     message    = "pgrust-etm-v3\0" || uint64_be(len(context)) || context ||
#                  data_bytes
#     tag        = HMAC-SHA256(key=mac_key, msg=message), lowercase hex.
#   The key value is never printed and is never accepted in argv; --mac-key-file
#   receives only the path to a key file (or a private 0600 temp file produced
#   by an operator KMS/HSM unwrap hook). KMS/HSM unwrap output is never placed
#   in argv/logs/meta/report.
#
# --context-file reads the canonical manifest/metadata bytes (authenticated
# with the ciphertext); "-" reads stdin. Output is the 64-hex tag unless
# --check HEX is used, in which case the tag is compared in constant time and
# the helper exits 0 on match and 1 on mismatch without printing anything.
use strict;
use warnings;
use Getopt::Long qw(GetOptionsFromArray);
use Digest::SHA qw(hmac_sha256 hmac_sha256_hex);

Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case bundling));

my ($key_file, $key_mode, $mac_key_file, $data_file, $context_file, $context_text, $check, $help);
$key_mode = 'passphrase';
my $ok = GetOptionsFromArray(
    \@ARGV,
    'key-file=s'      => \$key_file,
    'key-mode=s'      => \$key_mode,
    'mac-key-file=s'  => \$mac_key_file,
    'data=s'          => \$data_file,
    'context-file=s'  => \$context_file,
    'context=s'       => \$context_text,
    'check=s'         => \$check,
    'help|h'          => \$help,
);
if ($help) {
    print <<'USAGE';
Usage: hmac_sha256_file.pl (--key-file PATH [--key-mode passphrase|raw]
           | --mac-key-file PATH)
           --data PATH [--context-file PATH|- | --context STRING]
           [--check HEX]

Computes HMAC-SHA256 over the authenticated context and data bytes.
Without --mac-key-file, uses the W226 derived construction (v2):
  mac_key = HMAC-SHA256(key material, "pgrust-encrypt-then-mac-v1")
  tag = HMAC-SHA256(mac_key, "pgrust-etm-v2" || NUL || u64be(len(ctx)) || ctx || data)
With --mac-key-file, uses an independent raw key (>=32 bytes, owner-only,
non-symlink) with domain-separated W230 v3 construction:
  mac_key = HMAC-SHA256(independent key, "pgrust-encrypt-then-mac-key-v2")
  tag = HMAC-SHA256(mac_key, "pgrust-etm-v3" || NUL || u64be(len(ctx)) || ctx || data)
Passphrases use the first line (CR/LF stripped); raw mode uses the exact file
bytes (for an unwrapped DEK). Outputs lowercase hex, or with --check verifies
constant-time and exits 0/1. Key bytes are never printed or accepted in argv.
USAGE
    exit 0;
}
if (!$ok || @ARGV || (!defined $key_file && !defined $mac_key_file) || !defined $data_file
    || $key_mode !~ /\A(?:passphrase|raw)\z/) {
    print STDERR "hmac_sha256_file.pl: invalid arguments (need --data PATH and --key-file PATH or --mac-key-file PATH, plus optional --key-mode/--context-file/--context/--check)\n";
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

sub read_mac_key_file {
    my ($path) = @_;
    fail("MAC key file is a symlink") if -l $path;
    fail("MAC key file does not exist") unless -e $path;
    fail("MAC key file is not a regular readable file") unless -f $path && -r $path;
    my @st = stat($path);
    fail("cannot stat MAC key file") unless @st;
    my $mode = $st[2] & 07777;
    fail(sprintf("MAC key file permissions are %04o (must be owner-only 0400/0600; group/other/execute/special bits refused)", $mode))
        if (($mode & 07177) != 0) || (($mode & 0400) == 0);
    open(my $fh, '<:raw', $path) or fail("cannot open MAC key file");
    my $material = '';
    my $buf;
    while (1) {
        my $n = read($fh, $buf, 1024 * 1024);
        fail("failed to read MAC key file") unless defined $n;
        last if $n == 0;
        $material .= $buf;
        fail("MAC key file is too large (max 1048576 bytes)") if length($material) > 1048576;
    }
    close($fh) or fail("failed to close MAC key file");
    fail("MAC key file is empty") if length($material) == 0;
    if (length($material) < 32) {
        fail("MAC key file is too short (".length($material)." bytes; independent MAC key must be at least 32 raw bytes)");
    }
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

my ($mac_key, $domain);
if (defined $mac_key_file) {
    my $independent = read_mac_key_file($mac_key_file);
    $mac_key = hmac_sha256('pgrust-encrypt-then-mac-key-v2', $independent);
    $domain  = 'pgrust-etm-v3';
} else {
    my $material = read_key_file($key_file, $key_mode);
    $mac_key = hmac_sha256('pgrust-encrypt-then-mac-v1', $material);
    $domain  = 'pgrust-etm-v2';
}
my $context = read_context();

fail("data file does not exist") unless -e $data_file;
fail("data file is not a regular readable file") unless -f $data_file && -r $data_file;
open(my $dfh, '<:raw', $data_file) or fail("cannot open data file");

# Prefix is unambiguous: fixed domain, big-endian context length, context,
# then the streamed data bytes follow as the remainder of the HMAC message.
my $prefix = $domain . "\0" . pack('Q>', length($context)) . $context;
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
