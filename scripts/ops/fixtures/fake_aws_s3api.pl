#!/usr/bin/env perl
# Offline fake `aws` CLI for W244 offsite_worm_s3_provider.sh tests and live
# disposable-container stub drills. Simulates only s3api operations used by
# the provider (put-object, head-object, get-object, list-objects-v2) over a
# local JSON/body store. It intentionally does NOT contact AWS or touch the
# network, and it records only argv (never environment values) in the log.
use strict;
use warnings;
use JSON::PP;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);

sub fail_usage {
    my ($msg) = @_;
    print STDERR "fake-aws: usage error: $msg\n";
    exit 2;
}

sub aws_error {
    my ($msg) = @_;
    print STDERR "$msg\n";
    exit 254;
}

my @argv = @ARGV;
if (defined $ENV{FAKE_AWS_LOG} && $ENV{FAKE_AWS_LOG} ne '') {
    my $json = JSON::PP->new->canonical;
    open my $lf, '>>:raw', $ENV{FAKE_AWS_LOG} or aws_error("An error occurred (InternalError): cannot open fake log");
    print $lf $json->encode(\@argv), "\n";
    close $lf;
}

my $store = $ENV{FAKE_AWS_STORE};
aws_error("An error occurred (InternalError): FAKE_AWS_STORE not set") if !defined $store || $store eq '';
my $objdir = "$store/objects";

my $svc_idx = -1;
for my $i (0 .. $#argv) {
    if ($argv[$i] eq 's3api') {
        $svc_idx = $i;
        last;
    }
}
aws_error("An error occurred (InternalError): expected s3api service") if $svc_idx < 0;

# Validate global options before s3api (provider uses --output json plus
# optional --region/--endpoint-url). Keep parsing strict on option-value pairs.
my $g = 0;
while ($g < $svc_idx) {
    my $opt = $argv[$g];
    if ($opt =~ /^--(output|region|endpoint-url|profile|cli-read-timeout|cli-connect-timeout)$/) {
        aws_error("An error occurred (InternalError): missing value for $opt") if $g + 1 >= $svc_idx;
        $g += 2;
    } elsif ($opt =~ /^--[A-Za-z0-9-]+=/) {
        $g += 1;
    } elsif ($opt =~ /^--no-/) {
        $g += 1;
    } else {
        aws_error("An error occurred (InternalError): unexpected global argument $opt");
    }
}

my @rest = @argv[$svc_idx + 1 .. $#argv];
my $op = shift @rest // '';
aws_error("An error occurred (InternalError): missing s3api operation") if $op eq '';

my %opt;
my @pos;
while (@rest) {
    my $a = shift @rest;
    if ($a =~ /^--([A-Za-z0-9-]+)$/) {
        my $name = $1;
        aws_error("An error occurred (InternalError): missing value for --$name") unless @rest;
        $opt{$name} = shift @rest;
    } elsif ($a =~ /^--([A-Za-z0-9-]+)=(.*)$/) {
        $opt{$1} = $2;
    } else {
        push @pos, $a;
    }
}

sub opt_required {
    my ($name) = @_;
    aws_error("An error occurred (InternalError): missing --$name") unless defined $opt{$name} && $opt{$name} ne '';
    return $opt{$name};
}

sub object_id {
    my ($key) = @_;
    return sha256_hex($key);
}

sub object_paths {
    my ($key) = @_;
    my $id = object_id($key);
    return ("$objdir/$id.json", "$objdir/$id.body");
}

sub load_obj {
    my ($key) = @_;
    my ($state_path) = object_paths($key);
    return undef unless -f $state_path;
    open my $fh, '<:raw', $state_path or aws_error("An error occurred (InternalError): cannot read store");
    local $/;
    my $raw = <$fh>;
    close $fh;
    my $j = eval { JSON::PP->new->decode($raw) };
    aws_error("An error occurred (InternalError): corrupt fake store") if $@ || ref($j) ne 'HASH';
    return $j;
}

sub save_obj {
    my ($key, $meta, $body) = @_;
    my ($state_path, $body_path) = object_paths($key);
    make_path($objdir) unless -d $objdir;
    open my $bfh, '>:raw', $body_path or aws_error("An error occurred (InternalError): cannot write body");
    print $bfh $body;
    close $bfh;
    open my $sfh, '>:raw', $state_path or aws_error("An error occurred (InternalError): cannot write state");
    print $sfh JSON::PP->new->canonical->encode($meta);
    close $sfh;
}

sub iso_now {
    my @g = gmtime(time());
    return sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ',
        $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0]);
}

sub iso_from_epoch {
    my ($t) = @_;
    my @g = gmtime($t);
    return sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ',
        $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0]);
}

sub parse_metadata {
    my ($raw) = @_;
    my %m;
    return %m unless defined $raw && $raw ne '';
    for my $pair (split /,/, $raw) {
        my ($k, $v) = split /=/, $pair, 2;
        aws_error("An error occurred (InvalidArgument): bad metadata") unless defined $k && defined $v && $k ne '';
        $m{lc $k} = $v;
    }
    return %m;
}

sub print_json {
    my ($data) = @_;
    print JSON::PP->new->canonical->encode($data), "\n";
}

if ($op eq 'put-object') {
    my $bucket = opt_required('bucket');
    my $key = opt_required('key');
    my $body_path = opt_required('body');
    aws_error("An error occurred (NoSuchBucket): The specified bucket does not exist") if $ENV{FAKE_AWS_NO_BUCKET};
    aws_error("An error occurred (InternalError) when calling the PutObject operation: injected put failure") if $ENV{FAKE_AWS_FAIL_PUT};
    aws_error("An error occurred (PreconditionFailed) when calling the PutObject operation: At least one of the pre-conditions you specified did not hold") if $ENV{FAKE_AWS_PRECONDITION_FAIL};
    aws_error("An error occurred (NotImplemented) when calling the PutObject operation: conditional writes not implemented") if $ENV{FAKE_AWS_UNSUPPORTED_CONDITIONAL};
    aws_error("An error occurred (BadDigest) when calling the PutObject operation: The ContentSHA256 you specified did not match the calculated checksum") if $ENV{FAKE_AWS_BAD_DIGEST};
    aws_error("An error occurred (InvalidRequest) when calling the PutObject operation: Bucket is missing Object Lock Configuration") if $ENV{FAKE_AWS_BUCKET_NO_OBJECT_LOCK};

    open my $bfh, '<:raw', $body_path or aws_error("An error occurred (InvalidArgument): cannot read body");
    local $/;
    my $body = <$bfh>;
    $body = '' unless defined $body;
    close $bfh;

    my $existing = load_obj($key);
    if (defined $existing) {
        if (defined $opt{'if-none-match'} && $opt{'if-none-match'} eq '*') {
            aws_error("An error occurred (PreconditionFailed) when calling the PutObject operation: At least one of the pre-conditions you specified did not hold");
        }
    }

    my %metadata = parse_metadata($opt{metadata});
    if ($ENV{FAKE_AWS_WRONG_METADATA_ON_PUT}) {
        $metadata{'pgrust-sha256'} = '0' x 64;
    }
    my $lock_mode = $opt{'object-lock-mode'};
    my $retain_until = $opt{'object-lock-retain-until-date'};
    if ($ENV{FAKE_AWS_NO_LOCK_ON_PUT}) {
        $lock_mode = undef;
        $retain_until = undef;
    } elsif ($ENV{FAKE_AWS_EXPIRED_RETENTION_ON_PUT}) {
        $retain_until = '2020-01-01T00:00:00Z';
    } elsif ($ENV{FAKE_AWS_SHORT_RETENTION_ON_PUT}) {
        $retain_until = iso_from_epoch(time() + 3600);
    }

    my $id = object_id($key);
    my $etag = '"fake-' . substr(sha256_hex($key . "\0" . $body . "\0" . time()), 0, 16) . '"';
    my $version_id = 'v-' . time() . '-' . substr(sha256_hex($key . "\0" . time() . "\0" . int(rand(1000000))), 0, 8);
    my %meta = (
        key => $key,
        bucket => $bucket,
        version_id => $version_id,
        etag => $etag,
        content_length => length($body),
        last_modified => iso_now(),
        metadata => \%metadata,
        checksum_algorithm => defined $opt{'checksum-algorithm'} ? $opt{'checksum-algorithm'} : undef,
        storage_class => defined $opt{'storage-class'} ? $opt{'storage-class'} : 'STANDARD',
        server_side_encryption => defined $opt{'server-side-encryption'} ? $opt{'server-side-encryption'} : undef,
        ssekms_key_id => defined $opt{'ssekms-key-id'} ? $opt{'ssekms-key-id'} : undef,
        object_lock_mode => $lock_mode,
        object_lock_retain_until_date => $retain_until,
        if_none_match => defined $opt{'if-none-match'} ? $opt{'if-none-match'} : undef,
    );
    save_obj($key, \%meta, $body);
    print_json({
        ETag => $etag,
        VersionId => $version_id,
        ChecksumSHA256 => 'fake-checksum',
    });
    exit 0;
}

if ($op eq 'head-object') {
    aws_error("An error occurred (AccessDenied) when calling the HeadObject operation: injected head failure") if $ENV{FAKE_AWS_HEAD_ERROR};
    my $key = opt_required('key');
    my $obj = load_obj($key);
    aws_error("An error occurred (404) when calling the HeadObject operation: Not Found") unless defined $obj;
    if ($ENV{FAKE_AWS_HEAD_BAD_JSON}) {
        print "not-json\n";
        exit 0;
    }
    my %resp = (
        ETag => $obj->{etag},
        ContentLength => 0 + $obj->{content_length},
        LastModified => $obj->{last_modified},
        Metadata => ($ENV{FAKE_AWS_HEAD_NO_META} ? {} : $obj->{metadata}),
    );
    $resp{VersionId} = $obj->{version_id} unless $ENV{FAKE_AWS_HEAD_NO_VERSION};
    if (!$ENV{FAKE_AWS_HEAD_NO_LOCK}) {
        $resp{ObjectLockMode} = $obj->{object_lock_mode} if defined $obj->{object_lock_mode};
        $resp{ObjectLockRetainUntilDate} = $obj->{object_lock_retain_until_date}
            if defined $obj->{object_lock_retain_until_date};
    }
    if ($ENV{FAKE_AWS_HEAD_EXPIRED}) {
        $resp{ObjectLockMode} = 'COMPLIANCE';
        $resp{ObjectLockRetainUntilDate} = '2020-01-01T00:00:00Z';
    }
    print_json(\%resp);
    exit 0;
}

if ($op eq 'get-object') {
    aws_error("An error occurred (AccessDenied) when calling the GetObject operation: injected get failure") if $ENV{FAKE_AWS_GET_ERROR};
    my $key = opt_required('key');
    my $obj = load_obj($key);
    aws_error("An error occurred (NoSuchKey) when calling the GetObject operation: The specified key does not exist.") unless defined $obj;
    if (defined $opt{'version-id'} && $opt{'version-id'} ne $obj->{version_id}) {
        aws_error("An error occurred (NoSuchVersion) when calling the GetObject operation: The specified version does not exist.");
    }
    aws_error("An error occurred (InvalidArgument): get-object requires output path") unless @pos;
    my $out = $pos[-1];
    my ($state_path, $body_path) = object_paths($key);
    open my $bfh, '<:raw', $body_path or aws_error("An error occurred (InternalError): cannot read body");
    local $/;
    my $body = <$bfh>;
    $body = '' unless defined $body;
    close $bfh;
    if ($ENV{FAKE_AWS_GET_CORRUPT}) {
        if (length($body) > 0) {
            substr($body, 0, 1) = chr(ord(substr($body, 0, 1)) ^ 0x01);
        } else {
            $body = 'X';
        }
    }
    open my $ofh, '>:raw', $out or aws_error("An error occurred (InternalError): cannot write output");
    print $ofh $body;
    close $ofh;
    my %resp = (
        VersionId => $obj->{version_id},
        ETag => $obj->{etag},
        ContentLength => length($body),
        LastModified => $obj->{last_modified},
        Metadata => $obj->{metadata},
    );
    if ($ENV{FAKE_AWS_VERSION_MISMATCH}) {
        $resp{VersionId} = 'wrong-version';
    }
    print_json(\%resp);
    exit 0;
}

if ($op eq 'list-objects-v2') {
    aws_error("An error occurred (AccessDenied) when calling the ListObjectsV2 operation: injected list failure") if $ENV{FAKE_AWS_LIST_ERROR};
    my $prefix = defined $opt{prefix} ? $opt{prefix} : '';
    if ($ENV{FAKE_AWS_LIST_BAD_JSON}) {
        print "not-json\n";
        exit 0;
    }
    my @items;
    if (-d $objdir) {
        opendir my $dh, $objdir or aws_error("An error occurred (InternalError): cannot read store");
        my @files = grep { /\.json$/ } readdir $dh;
        closedir $dh;
        for my $file (@files) {
            open my $fh, '<:raw', "$objdir/$file" or next;
            local $/;
            my $raw = <$fh>;
            close $fh;
            my $j = eval { JSON::PP->new->decode($raw) };
            next if $@ || ref($j) ne 'HASH';
            next unless index($j->{key}, $prefix) == 0;
            push @items, $j;
        }
    }
    @items = sort { $a->{key} cmp $b->{key} } @items;
    my $offset = 0;
    if (defined $opt{'continuation-token'}) {
        my $tok = $opt{'continuation-token'};
        if ($tok =~ /^tok-(\d+)$/) {
            $offset = 0 + $1;
        } elsif ($ENV{FAKE_AWS_LIST_LOOP} && $tok eq 'loop') {
            $offset = 0;
        } else {
            aws_error("An error occurred (InvalidArgument): invalid continuation token");
        }
    }
    my $page_size = 1000;
    if (defined $ENV{FAKE_AWS_LIST_PAGE_SIZE} && $ENV{FAKE_AWS_LIST_PAGE_SIZE} =~ /^[1-9][0-9]*$/) {
        $page_size = 0 + $ENV{FAKE_AWS_LIST_PAGE_SIZE};
    }
    my $end = $offset + $page_size;
    $end = scalar(@items) if $end > scalar(@items);
    my @page;
    for my $i ($offset .. $end - 1) {
        last if $i >= scalar(@items);
        my $it = $items[$i];
        push @page, {
            Key => $it->{key},
            LastModified => $it->{last_modified},
            ETag => $it->{etag},
            Size => 0 + $it->{content_length},
            StorageClass => (defined $it->{storage_class} ? $it->{storage_class} : 'STANDARD'),
        };
    }
    my $json = JSON::PP->new->canonical;
    my $truncated = ($end < scalar(@items)) ? 1 : 0;
    my $next_token;
    if ($ENV{FAKE_AWS_LIST_LOOP}) {
        $truncated = 1;
        $next_token = 'loop';
    } elsif ($ENV{FAKE_AWS_LIST_MISSING_TOKEN}) {
        $truncated = 1;
        $next_token = undef;
    } elsif ($truncated) {
        $next_token = 'tok-' . $end;
    }
    my %resp = (
        Contents => \@page,
        IsTruncated => ($truncated ? $json->true : $json->false),
    );
    $resp{NextContinuationToken} = $next_token if defined $next_token;
    print_json(\%resp);
    exit 0;
}

aws_error("An error occurred (InvalidAction): unsupported fake s3api operation $op");
