#!/usr/bin/env perl
# Strict JSON validation/parsing helper for the offsite/WORM provider contract
# (scripts/ops/offsite_worm.sh, offsite_worm_local_provider.sh, fixture
# providers). Uses core JSON::PP only. Never echoes raw provider stdout/stderr
# on validation errors.
#
# Modes:
#   record OPERATION FILE   Validate a put/stat/get provider result and emit
#                           shell-safe OWR_* assignments (single-quoted).
#   list FILE               Validate a list provider result; emit
#                           "#provider\tNAME" then one TSV row per object.
#   config FILE             Validate a flat JSON object config; emit shell-safe
#                           CFG_<key> assignments.
#   status JOURNAL NOW_UTC  Validate an append-only journal JSONL file and
#                           emit a pgrust-offsite-worm-status-v1 JSON report.
use strict;
use warnings;
use JSON::PP;
use Digest::SHA qw(sha256_hex);
use Cwd ();

my $RESULT_SCHEMA = 'pgrust-offsite-worm-provider-result-v1';
my $JOURNAL_SCHEMA = 'pgrust-offsite-worm-journal-v1';
my $STATUS_SCHEMA = 'pgrust-offsite-worm-status-v1';

my $JSON = JSON::PP->new->utf8->allow_nonref(0)->allow_blessed(0)->allow_unknown(0);
my $JSON_OUT = JSON::PP->new->utf8->canonical(1)->pretty(1);

sub fail_msg {
    my ($msg) = @_;
    print STDERR "offsite_worm_json: $msg\n";
    exit 1;
}

sub is_bool_val {
    my ($v) = @_;
    return ref($v) eq 'JSON::PP::Boolean';
}

sub is_string_val {
    my ($v) = @_;
    return 0 if !defined($v) || ref($v) || is_bool_val($v);
    my $re = JSON::PP->new->utf8->allow_nonref(1)->encode($v);
    return substr($re, 0, 1) eq '"';
}

sub is_number_val {
    my ($v) = @_;
    return 0 if !defined($v) || ref($v) || is_bool_val($v);
    my $re = JSON::PP->new->utf8->allow_nonref(1)->encode($v);
    return substr($re, 0, 1) ne '"';
}

sub safe_str {
    my ($v) = @_;
    return 0 if !is_string_val($v);
    return 0 if !utf8::is_utf8($v) && $v =~ /[\x00-\x1f\x7f]/;
    return 0 if $v =~ /[\x00-\x1f\x7f]/;
    return 1;
}

sub check_utc {
    my ($v) = @_;
    return 0 if !defined($v) || !is_string_val($v);
    return $v =~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/;
}

sub check_key {
    my ($v) = @_;
    return 0 if !safe_str($v);
    return 0 if length($v) < 1 || length($v) > 1024;
    return 0 if $v =~ m{\A/} || $v =~ m{/\z} || $v =~ m{//};
    my @parts = split m{/}, $v, -1;
    for my $p (@parts) {
        return 0 if $p eq '' || $p eq '.' || $p eq '..';
        return 0 if $p !~ /\A[A-Za-z0-9._-]+\z/;
    }
    return 1;
}

sub check_relpath {
    my ($v) = @_;
    return check_key($v);
}

sub check_sha {
    my ($v) = @_;
    return 0 if !is_string_val($v);
    return $v =~ /\A[0-9a-fA-F]{64}\z/;
}

sub check_uint {
    my ($v, $max_digits) = @_;
    $max_digits ||= 18;
    return 0 if !is_number_val($v);
    my $s = "$v";
    return 0 if $s !~ /\A(?:0|[1-9][0-9]*)\z/;
    return 0 if length($s) > $max_digits;
    return 1;
}

sub check_mode {
    my ($v) = @_;
    return 0 if !is_string_val($v);
    return $v eq 'COMPLIANCE' || $v eq 'GOVERNANCE' || $v eq 'none';
}

sub check_version {
    my ($v) = @_;
    return 0 if !safe_str($v);
    return 0 if length($v) < 1 || length($v) > 256;
    return $v =~ /\A[A-Za-z0-9._:\@+=\/-]+\z/;
}

sub check_provider {
    my ($v) = @_;
    return 0 if !safe_str($v);
    return 0 if length($v) < 1 || length($v) > 128;
    return $v =~ /\A[A-Za-z0-9._-]+\z/;
}

sub check_etag {
    my ($v) = @_;
    return 0 if !is_string_val($v);
    return 0 if length($v) > 256;
    return $v =~ /\A[A-Za-z0-9._:\/\+="?-]+\z/;
}

sub sq {
    my ($s) = @_;
    $s = '' if !defined $s;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

sub read_file_raw {
    my ($path) = @_;
    open my $fh, '<:raw', $path or fail_msg("cannot read input file");
    local $/;
    my $data = <$fh>;
    close $fh;
    return defined $data ? $data : '';
}

sub decode_json_file {
    my ($path) = @_;
    my $data = read_file_raw($path);
    return undef if length($data) > 1048576;
    my $obj = eval { $JSON->decode($data) };
    return undef if $@;
    return $obj;
}

sub validate_object_record {
    my ($obj, $expected_op, $expected_key, $prefix) = @_;
    fail_msg('result is not a JSON object') if ref($obj) ne 'HASH';
    my $schema = $obj->{schema};
    fail_msg('missing/invalid schema') if !defined($schema) || $schema ne $RESULT_SCHEMA;
    my $op = $obj->{operation};
    fail_msg('missing/invalid operation') if !defined($op) || !is_string_val($op) || $op ne $expected_op;
    my $status = $obj->{status};
    fail_msg('missing/invalid status') if !defined($status) || !is_string_val($status);
    if ($expected_op eq 'put') {
        fail_msg('invalid put status') if $status ne 'stored' && $status ne 'exists';
    } else {
        fail_msg('invalid stat/get status') if $status ne 'present';
    }
    my $key = $obj->{key};
    fail_msg('missing/invalid key') if !check_key($key);
    fail_msg('result key mismatch') if defined($expected_key) && $expected_key ne '' && $key ne $expected_key;
    my $version = $obj->{version_id};
    fail_msg('missing/invalid version_id') if !check_version($version);
    my $sha = $obj->{sha256};
    fail_msg('missing/invalid sha256') if !check_sha($sha);
    $sha = lc($sha);
    my $bytes = $obj->{bytes};
    fail_msg('missing/invalid bytes') if !check_uint($bytes, 18);
    my $mode = $obj->{object_lock_mode};
    fail_msg('missing/invalid object_lock_mode') if !check_mode($mode);
    fail_msg('missing retain_until_utc field') if !exists $obj->{retain_until_utc};
    my $retain = $obj->{retain_until_utc};
    my $retain_is_null = 0;
    my $retain_s = '';
    if (!defined $retain) {
        $retain_is_null = 1;
    } else {
        fail_msg('invalid retain_until_utc') if !check_utc($retain);
        $retain_s = $retain;
    }
    my $worm = $obj->{worm_proven};
    fail_msg('missing/invalid worm_proven') if !is_bool_val($worm);
    my $worm_s = $worm ? 'true' : 'false';
    my $provider = $obj->{provider};
    fail_msg('missing/invalid provider') if !check_provider($provider);
    my $etag = exists $obj->{etag} ? $obj->{etag} : undef;
    my $etag_is_null = 0;
    my $etag_s = '';
    if (!defined $etag) {
        $etag_is_null = 1;
    } else {
        fail_msg('invalid etag') if !check_etag($etag);
        $etag_s = $etag;
    }

    print 'OWR_SCHEMA=', sq($RESULT_SCHEMA), "\n";
    print 'OWR_OPERATION=', sq($op), "\n";
    print 'OWR_STATUS=', sq($status), "\n";
    print 'OWR_KEY=', sq($key), "\n";
    print 'OWR_VERSION_ID=', sq($version), "\n";
    print 'OWR_SHA256=', sq($sha), "\n";
    print 'OWR_BYTES=', sq("$bytes"), "\n";
    print 'OWR_OBJECT_LOCK_MODE=', sq($mode), "\n";
    print 'OWR_RETAIN_UNTIL_UTC=', sq($retain_s), "\n";
    print 'OWR_RETAIN_IS_NULL=', sq("$retain_is_null"), "\n";
    print 'OWR_WORM_PROVEN=', sq($worm_s), "\n";
    print 'OWR_PROVIDER=', sq($provider), "\n";
    print 'OWR_ETAG=', sq($etag_s), "\n";
    print 'OWR_ETAG_IS_NULL=', sq("$etag_is_null"), "\n";
}

sub list_mode {
    my ($file) = @_;
    my $obj = decode_json_file($file);
    fail_msg('malformed or oversized JSON result') if !defined($obj);
    fail_msg('result is not a JSON object') if ref($obj) ne 'HASH';
    fail_msg('missing/invalid schema') if !defined($obj->{schema}) || !is_string_val($obj->{schema}) || $obj->{schema} ne $RESULT_SCHEMA;
    fail_msg('missing/invalid operation') if !defined($obj->{operation}) || !is_string_val($obj->{operation}) || $obj->{operation} ne 'list';
    fail_msg('missing/invalid provider') if !defined($obj->{provider}) || !check_provider($obj->{provider});
    if (exists $obj->{next_token} && defined $obj->{next_token}) {
        fail_msg('pagination next_token is not supported by v1 manager');
    }
    my $objs = $obj->{objects};
    fail_msg('missing/invalid objects array') if !defined($objs) || ref($objs) ne 'ARRAY';
    my @rows;
    for my $o (@$objs) {
        fail_msg('list object is not a JSON object') if ref($o) ne 'HASH';
        my $key = $o->{key}; fail_msg('list object missing/invalid key') if !check_key($key);
        my $bytes = $o->{bytes}; fail_msg('list object missing/invalid bytes') if !check_uint($bytes, 18);
        my $sha = $o->{sha256}; fail_msg('list object missing/invalid sha256') if !check_sha($sha); $sha = lc($sha);
        my $ver = $o->{version_id}; fail_msg('list object missing/invalid version_id') if !check_version($ver);
        my $mode = $o->{object_lock_mode}; fail_msg('list object missing/invalid object_lock_mode') if !check_mode($mode);
        fail_msg('list object missing retain_until_utc field') if !exists $o->{retain_until_utc};
        my $retain = $o->{retain_until_utc};
        my $retain_s = '-';
        if (defined $retain) {
            fail_msg('list object invalid retain_until_utc') if !check_utc($retain);
            $retain_s = $retain;
        }
        my $worm = $o->{worm_proven};
        fail_msg('list object missing/invalid worm_proven') if !is_bool_val($worm);
        my $worm_s = $worm ? 'true' : 'false';
        my $etag_s = '-';
        if (exists $o->{etag} && defined $o->{etag}) {
            fail_msg('list object invalid etag') if !check_etag($o->{etag});
            $etag_s = $o->{etag};
        }
        push @rows, join("\t", $key, "$bytes", $sha, $ver, $mode, $retain_s, $worm_s, $etag_s);
    }
    print "#provider\t", $obj->{provider}, "\n";
    for my $r (sort { (split /\t/, $a)[0] cmp (split /\t/, $b)[0] } @rows) {
        print $r, "\n";
    }
}

sub config_mode {
    my ($file) = @_;
    my $obj = decode_json_file($file);
    fail_msg('malformed or oversized JSON config') if !defined($obj);
    fail_msg('config is not a JSON object') if ref($obj) ne 'HASH';
    my @keys = sort keys %$obj;
    fail_msg('config has no keys') if !@keys;
    for my $k (@keys) {
        fail_msg('invalid config key name') if $k !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
        my $v = $obj->{$k};
        fail_msg('config value must be a scalar string/number/bool') if !defined($v) || ref($v) || is_bool_val($v);
        my $s = "$v";
        fail_msg('config value contains control characters') if $s =~ /[\x00-\x1f\x7f]/;
        fail_msg('config value too long') if length($s) > 4096;
        print 'CFG_', $k, '=', sq($s), "\n";
    }
}

sub journal_mode {
    my ($file, $now_utc) = @_;
    fail_msg('invalid status timestamp') if !check_utc($now_utc);
    open my $fh, '<:raw', $file or fail_msg('cannot read journal');
    my %by_type;
    my %by_op;
    my %by_status;
    my %keys_seen;
    my @objects;
    my $total = 0;
    my $latest = '';
    my $line_no = 0;
    while (my $line = <$fh>) {
        $line_no++;
        $line =~ s/\r?\n\z//;
        next if $line =~ /\A\s*\z/;
        my $obj = eval { $JSON->decode($line) };
        fail_msg("malformed journal JSON at line $line_no") if $@ || ref($obj) ne 'HASH';
        fail_msg("invalid journal schema at line $line_no")
            if !defined($obj->{schema}) || !is_string_val($obj->{schema}) || $obj->{schema} ne $JOURNAL_SCHEMA;
        my $rtype = $obj->{record_type};
        fail_msg("invalid journal record_type at line $line_no")
            if !defined($rtype) || !is_string_val($rtype) || ($rtype ne 'object' && $rtype ne 'run');
        my $op = $obj->{operation};
        fail_msg("invalid journal operation at line $line_no")
            if !defined($op) || !is_string_val($op) || $op !~ /\A[A-Za-z0-9._-]{1,64}\z/;
        my $status = $obj->{status};
        fail_msg("invalid journal status at line $line_no")
            if !defined($status) || !is_string_val($status) || $status !~ /\A[A-Za-z0-9._-]{1,64}\z/;
        my $ts = $obj->{recorded_at_utc};
        fail_msg("invalid journal recorded_at_utc at line $line_no") if !check_utc($ts);
        $total++;
        $by_type{$rtype}++;
        $by_op{$op}++;
        $by_status{$status}++;
        $latest = $ts if $ts gt $latest;
        if ($rtype eq 'object') {
            my $key = $obj->{key};
            fail_msg("invalid journal object key at line $line_no") if !check_key($key);
            $keys_seen{$key} = 1;
            my %rec = (
                key => $key,
                operation => $op,
                status => $status,
                recorded_at_utc => $ts,
            );
            for my $f (qw(source_file sha256 version_id object_lock_mode retain_until_utc provider)) {
                if (exists $obj->{$f} && defined $obj->{$f}) {
                    fail_msg("invalid journal field $f at line $line_no") if ref($obj->{$f});
                    $rec{$f} = $obj->{$f};
                }
            }
            if (exists $obj->{bytes} && defined $obj->{bytes}) {
                fail_msg("invalid journal bytes at line $line_no") if !check_uint($obj->{bytes}, 18);
                $rec{bytes} = 0 + $obj->{bytes};
            }
            if (exists $obj->{worm_proven}) {
                fail_msg("invalid journal worm_proven at line $line_no") if !is_bool_val($obj->{worm_proven});
                $rec{worm_proven} = $obj->{worm_proven} ? JSON::PP::true : JSON::PP::false;
            }
            push @objects, \%rec;
        }
    }
    close $fh;
    my %report = (
        schema => $STATUS_SCHEMA,
        journal => $file,
        generated_at_utc => $now_utc,
        total_records => $total,
        object_record_count => scalar(@objects),
        run_record_count => ($by_type{'run'} || 0),
        unique_keys => scalar(keys %keys_seen),
        records_by_record_type => \%by_type,
        records_by_operation => \%by_op,
        records_by_status => \%by_status,
        latest_recorded_at_utc => ($latest eq '' ? undef : $latest),
        objects => \@objects,
    );
    print $JSON_OUT->encode(\%report);
}

sub walk_source_tree {
    my ($root, $prefix, $files, $dirs) = @_;
    opendir my $dh, $root or fail_msg('cannot read source directory');
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir $dh;
    for my $e (@entries) {
        fail_msg('unsafe source entry name') if $e !~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/;
        my $rel = $prefix eq '' ? $e : "$prefix/$e";
        my $path = "$root/$e";
        my @st = lstat($path);
        fail_msg('cannot stat source entry') if !@st;
        fail_msg('symlink in source directory is refused') if -l _;
        if (-d _) {
            push @$dirs, $rel;
            walk_source_tree($path, $rel, $files, $dirs);
        } elsif (-f _) {
            fail_msg('source file is not readable') if !-r _;
            $files->{$rel} = { path => $path, mode => ($st[2] & 0777), bytes => $st[7], st => \@st };
        } else {
            fail_msg('non-regular entry in source directory is refused');
        }
    }
}

sub read_source_lines {
    my ($path, $label) = @_;
    open my $fh, '<:raw', $path or fail_msg("cannot read $label");
    local $/;
    my $data = <$fh>;
    close $fh;
    fail_msg("oversized $label") if length($data) > 10485760;
    return split /\n/, $data, -1;
}

sub file_sha_bytes {
    my ($entry) = @_;
    my $path = $entry->{path};
    my $bytes = -s $path;
    fail_msg('cannot stat source file size') if !defined $bytes;
    open my $fh, '<:raw', $path or fail_msg('cannot read source file');
    my $sha = Digest::SHA->new(256);
    $sha->addfile($fh);
    close $fh;
    return (lc($sha->hexdigest), $bytes);
}

sub source_mode {
    my ($dir) = @_;
    fail_msg('source directory is a symlink') if -l $dir;
    fail_msg('source directory does not exist or is not a directory') if !-d $dir;
    fail_msg('source directory is not readable/searchable') if !-r $dir || !-x $dir;
    my $canon = Cwd::abs_path($dir);
    fail_msg('cannot resolve source directory') if !defined $canon;
    my (%files, @dirs);
    walk_source_tree($canon, '', \%files, \@dirs);

    my @manifests = sort grep { $_ eq 'immutable-manifest.tsv' || $_ =~ m{/immutable-manifest\.tsv\z} } keys %files;
    fail_msg('missing immutable-manifest.tsv in source directory') if !@manifests;

    my %covered;
    my %manifest_dirs;
    for my $mrel (@manifests) {
        my $mfile = $files{$mrel};
        my $mdir = $mrel =~ m{\A(.*)/immutable-manifest\.tsv\z} ? $1 : '';
        fail_msg('duplicate immutable manifest directory') if exists $manifest_dirs{$mdir};
        $manifest_dirs{$mdir} = 1;
        my $prefix = $mdir eq '' ? '' : "$mdir/";
        my @lines = read_source_lines($mfile->{path}, 'immutable manifest');
        my $header = shift @lines;
        $header = '' if !defined $header;
        $header =~ s/\r\z//;
        my ($fmt, $kind, $version);
        if ($header eq '# format=pgrust-immutable-offsite-manifest-v2') { $kind = 'logical'; $version = 2; $fmt = 'logical-v2'; }
        elsif ($header eq '# format=pgrust-immutable-offsite-manifest-v3') { $kind = 'logical'; $version = 3; $fmt = 'logical-v3'; }
        elsif ($header eq '# format=pgrust-wal-archive-immutable-manifest-v2') { $kind = 'wal'; $version = 2; $fmt = 'wal-v2'; }
        elsif ($header eq '# format=pgrust-wal-archive-immutable-manifest-v3') { $kind = 'wal'; $version = 3; $fmt = 'wal-v3'; }
        elsif ($header eq '# format=pgrust-basebackup-immutable-manifest-v2') { $kind = 'basebackup'; $version = 2; $fmt = 'basebackup-v2'; }
        elsif ($header eq '# format=pgrust-basebackup-immutable-manifest-v3') { $kind = 'basebackup'; $version = 3; $fmt = 'basebackup-v3'; }
        else { fail_msg('invalid immutable-manifest.tsv header (expected supported v2/v3 format)'); }
        my $expect_fields = $kind eq 'logical' ? ($version == 2 ? 9 : 11) : ($version == 2 ? 10 : 12);
        my $count = 0;
        my $expected_companion_rows = -1;
        my %seen_refs;
        $covered{$mrel} = 1;
        for my $line (@lines) {
            $line =~ s/\r\z//;
            next if $line =~ /\A\s*\z/;
            if ($line =~ /\A#/) {
                next;
            }
            my @f = split /\t/, $line, -1;
            fail_msg("malformed immutable manifest record in $fmt") if @f != $expect_fields;
            fail_msg("invalid verified_at_utc in $fmt") if $f[0] !~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/;
            my ($ref, $sha, $bytes, $mode, $enc, $key, $mac_alg, $cmac);
            if ($kind eq 'logical') {
                $ref = $f[1]; $sha = $f[2]; $bytes = $f[3]; $enc = $f[4]; $key = $f[5];
                $mode = $f[6]; $mac_alg = $f[7]; $cmac = $f[8];
                fail_msg('invalid immutable logical backup_file') if $ref !~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\.(?:dump|dump\.enc)\z/ || $ref =~ m{\A\.};
            } else {
                $ref = $f[2]; $sha = $f[3]; $bytes = $f[4]; $enc = $f[5]; $key = $f[6];
                $mode = $f[7]; $mac_alg = $f[8]; $cmac = $f[9];
                fail_msg('invalid immutable manifest stored_name') if $ref !~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/ || $ref =~ m{\A\.};
                if ($kind eq 'basebackup') {
                    fail_msg('invalid basebackup stored_name') if $ref ne 'basebackup.tar.enc';
                } else {
                    fail_msg('invalid WAL stored_name') if $ref !~ /\.enc\z/;
                }
            }
            fail_msg('invalid immutable manifest filename') if $ref =~ m{/} || $ref eq '.' || $ref eq '..';
            fail_msg("duplicate immutable manifest record for $ref") if $seen_refs{$ref}++;
            fail_msg('invalid immutable manifest sha256') if $sha !~ /\A[0-9a-fA-F]{64}\z/;
            $sha = lc($sha);
            fail_msg('invalid immutable manifest bytes') if $bytes !~ /\A(?:0|[1-9][0-9]{0,17})\z/;
            fail_msg('invalid encryption field in immutable manifest') if $enc !~ /\A(?:none|openssl-aes-256-cbc|kms-envelope)\z/;
            fail_msg('invalid key_id in immutable manifest') if $key !~ /\A[A-Za-z0-9._:\@-]{1,256}\z/;
            fail_msg('invalid mode in immutable manifest') if $mode !~ /\A0?[0-7]{3,4}\z/;
            my $mode_num = oct($mode);
            fail_msg('immutable manifest record has write bits') if ($mode_num & 0222) != 0;
            fail_msg('invalid mac_alg in immutable manifest') if $mac_alg !~ /\A(?:none|hmac-sha256)\z/;
            fail_msg('invalid ciphertext_mac in immutable manifest') if !($cmac eq 'none' || $cmac =~ /\A[0-9a-fA-F]{64}\z/);
            if ($enc eq 'none') {
                fail_msg('unencrypted immutable record has MAC fields') if $mac_alg ne 'none' || $cmac ne 'none';
            } else {
                fail_msg('encrypted immutable record missing MAC') if $mac_alg ne 'hmac-sha256' || $cmac eq 'none';
            }
            if ($version == 3) {
                my $src = $kind eq 'logical' ? $f[9] : $f[10];
                my $kid = $kind eq 'logical' ? $f[10] : $f[11];
                fail_msg('invalid mac_key_source in immutable manifest') if $src !~ /\A(?:derived|independent|none)\z/;
                fail_msg('invalid mac_key_id in immutable manifest') if $kid !~ /\A[A-Za-z0-9._:\@-]{1,256}\z/;
            }
            my $rel = $prefix . $ref;
            fail_msg("immutable manifest references missing file: $ref") if !exists $files{$rel};
            my $entry = $files{$rel};
            fail_msg("immutable manifest entry has write bits: $ref") if ($entry->{mode} & 0222) != 0;
            my ($actual_sha, $actual_bytes) = file_sha_bytes($entry);
            fail_msg("immutable manifest sha256 mismatch for $ref") if $actual_sha ne $sha;
            fail_msg("immutable manifest bytes mismatch for $ref") if $actual_bytes != $bytes;
            $covered{$rel} = 1;
            my %dir_allowed;
            if ($kind eq 'logical') {
                for my $side ($ref . '.sha256', $ref . '.meta') {
                    my $srel = $prefix . $side;
                    fail_msg("missing logical sidecar $side") if !exists $files{$srel};
                    my $se = $files{$srel};
                    fail_msg("logical sidecar has write bits: $side") if ($se->{mode} & 0222) != 0;
                }
                my @sha_lines = read_source_lines($files{$prefix . $ref . '.sha256'}{path}, 'checksum sidecar');
                my @nonempty = grep { /\S/ } @sha_lines;
                fail_msg("malformed checksum sidecar for $ref") if @nonempty != 1;
                fail_msg("checksum sidecar mismatch for $ref") if $nonempty[0] !~ /\A([0-9a-fA-F]{64})  (\Q$ref\E)\z/ || lc($1) ne $sha;
                my @mlines = read_source_lines($files{$prefix . $ref . '.meta'}{path}, 'metadata sidecar');
                my %meta;
                for my $ml (@mlines) {
                    $ml =~ s/\r\z//;
                    if ($ml =~ /\A([A-Za-z0-9_]+)=(.*)\z/) { $meta{$1} = $2; }
                }
                fail_msg("metadata sidecar mismatch for $ref")
                    if !defined($meta{format}) || $meta{format} ne 'pgrust-backup-metadata-v1'
                    || !defined($meta{backup_file}) || $meta{backup_file} ne $ref
                    || !defined($meta{sha256}) || lc($meta{sha256}) ne $sha
                    || !defined($meta{dump_bytes}) || $meta{dump_bytes} ne $bytes;
                $covered{$prefix . $ref . '.sha256'} = 1;
                $covered{$prefix . $ref . '.meta'} = 1;
                if (exists $files{$prefix . 'offsite-manifest.tsv'}) {
                    $covered{$prefix . 'offsite-manifest.tsv'} = 1;
                }
            } else {
                my $companion = $kind eq 'basebackup' ? 'basebackup-manifest.tsv' : 'wal-archive-manifest.tsv';
                my $crel = $prefix . $companion;
                fail_msg("missing $companion in immutable directory") if !exists $files{$crel};
                my @clines = read_source_lines($files{$crel}{path}, $companion);
                my $ch = shift @clines;
                $ch = '' if !defined $ch;
                $ch =~ s/\r\z//;
                my $cfmt;
                if ($kind eq 'basebackup') {
                    if ($ch eq '# format=pgrust-basebackup-manifest-v2') { $cfmt = 2; }
                    elsif ($ch eq '# format=pgrust-basebackup-manifest-v3') { $cfmt = 3; }
                    else { fail_msg('invalid basebackup-manifest.tsv header'); }
                } else {
                    if ($ch eq '# format=pgrust-wal-archive-manifest-v2') { $cfmt = 2; }
                    elsif ($ch eq '# format=pgrust-wal-archive-manifest-v3') { $cfmt = 3; }
                    else { fail_msg('invalid wal-archive-manifest.tsv header'); }
                }
                my $crow_count = 0;
                my $companion_matched = 0;
                for my $cl (@clines) {
                    $cl =~ s/\r\z//;
                    next if $cl =~ /\A\s*\z/ || $cl =~ /\A#/;
                    my @cf = split /\t/, $cl, -1;
                    my $want = $kind eq 'basebackup' ? ($cfmt == 2 ? 13 : 15) : ($cfmt == 2 ? 12 : 14);
                    fail_msg("malformed $companion record") if @cf != $want;
                    $crow_count++;
                    next if $cf[2] ne $ref;
                    if ($kind eq 'basebackup') {
                        fail_msg('basebackup manifest record does not match immutable object')
                            if lc($cf[6]) ne $sha || $cf[7] ne $bytes;
                    } else {
                        fail_msg('WAL manifest record does not match immutable object')
                            if lc($cf[5]) ne $sha || $cf[6] ne $bytes;
                    }
                    $companion_matched = 1;
                }
                fail_msg("$companion has no record for $ref") if !$companion_matched;
                if ($expected_companion_rows >= 0 && $crow_count != $expected_companion_rows) {
                    fail_msg("$companion record count changed while validating");
                }
                $expected_companion_rows = $crow_count;
                fail_msg("$companion has no records") if $crow_count < 1;
                $covered{$prefix . $ref} = 1;
                $covered{$crel} = 1;
            }
            $count++;
        }
        fail_msg("immutable manifest has no records: $mrel") if $count < 1;
        if ($kind ne 'logical' && $expected_companion_rows != $count) {
            fail_msg('companion manifest record count does not match immutable manifest records');
        }
    }
    for my $rel (sort keys %files) {
        fail_msg("unexpected extra file in source directory: $rel") if !$covered{$rel};
    }
    for my $rel (sort keys %files) {
        my ($sha, $bytes) = file_sha_bytes($files{$rel});
        print join("\t", $rel, $sha, "$bytes"), "\n";
    }
}

my $mode = shift @ARGV;
if (!defined $mode) {
    fail_msg('usage: record OP FILE | list FILE | config FILE | status JOURNAL NOW_UTC | source DIR');
}
if ($mode eq 'record') {
    my $op = shift @ARGV;
    my $file = shift @ARGV;
    fail_msg('usage: record OP FILE') if !defined($op) || !defined($file) || @ARGV;
    fail_msg('invalid operation') if $op ne 'put' && $op ne 'stat' && $op ne 'get';
    my $obj = decode_json_file($file);
    fail_msg('malformed or oversized JSON result') if !defined($obj);
    validate_object_record($obj, $op, undef, '');
} elsif ($mode eq 'list') {
    my $file = shift @ARGV;
    fail_msg('usage: list FILE') if !defined($file) || @ARGV;
    list_mode($file);
} elsif ($mode eq 'config') {
    my $file = shift @ARGV;
    fail_msg('usage: config FILE') if !defined($file) || @ARGV;
    config_mode($file);
} elsif ($mode eq 'status') {
    my $file = shift @ARGV;
    my $now = shift @ARGV;
    fail_msg('usage: status JOURNAL NOW_UTC') if !defined($file) || !defined($now) || @ARGV;
    journal_mode($file, $now);
} elsif ($mode eq 'source') {
    my $dir = shift @ARGV;
    fail_msg('usage: source DIR') if !defined($dir) || @ARGV;
    source_mode($dir);
} else {
    fail_msg('unknown mode');
}
