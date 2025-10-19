#!/usr/bin/env perl

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/lib";
use MemcachedTest;
use IO::Socket qw(AF_INET SOCK_STREAM);
use IO::Select;
use Time::HiRes qw(time);

if (!supports_proxy()) {
    plan skip_all => 'proxy not enabled';
    exit 0;
}

# Set up some server sockets.
sub mock_server {
    my $port = shift;
    my $srv = IO::Socket->new(
        Domain => AF_INET,
        Type => SOCK_STREAM,
        Proto => 'tcp',
        LocalHost => '127.0.0.1',
        LocalPort => $port,
        ReusePort => 1,
        Listen => 5) || die "IO::Socket: $@";
    return $srv;
}

# Accept and validate a new backend connection.
sub accept_backend {
    my $srv = shift;
    my $be = $srv->accept();
    $be->autoflush(1);
    ok(defined $be, "mock backend created");
    like(<$be>, qr/version/, "received version command");
    print {$be} "VERSION 1.0.0-mock\r\n";
    return $be;
}

my @mocksrvs = ();
for my $port (11511, 11512, 11513, 11514) {
    my $srv = mock_server($port);
    ok(defined $srv, "mock server created on port $port");
    push(@mocksrvs, $srv);
}

my $p_srv = new_memcached('-o proxy_config=./t/proxy_tko_config.lua -t 1');
my $ps = $p_srv->sock;
$ps->autoflush(1);

# set up server backend sockets.
my @mbe = ();
for my $msrv (@mocksrvs) {
    my $be = accept_backend($msrv);
    push(@mbe, $be);
}

# Test 1: Basic connectivity works before TKO
{
    print $ps "get tko_test\r\n";
    # Note: Must assign array element to scalar first - <$mbe[0]> doesn't work in Perl
    # because the readline operator <> needs a simple scalar filehandle, not an array element
    my $be = $mbe[0];
    my $line = <$be>;
    is($line, "get tko_test\r\n", "backend received get command");
    print {$mbe[0]} "VALUE tko_test 0 5\r\nhello\r\nEND\r\n";
    
    my $response = <$ps>;
    like($response, qr/VALUE tko_test/, "Got VALUE response");
    <$ps>; # consume data line
    <$ps>; # consume END line
}

# Test 2: Test soft TKO after multiple failures (configured for 3 failures)
{
    # Close first backend to trigger failures
    close($mbe[0]);
    
    # Send 3 requests to trigger TKO (failuresuntiltko = 3)
    for my $i (1..3) {
        print $ps "get tko_fail_$i\r\n";
        my $response = <$ps>;
        like($response, qr/SERVER_ERROR/, "Failure $i produces error");
    }
    
    # Check TKO stats
    print $ps "stats proxy\r\n";
    my $found_tko = 0;
    while (my $line = <$ps>) {
        last if $line =~ /^END/;
        if ($line =~ /STAT backend_marked_tko (\d+)/) {
            $found_tko = $1;
        }
    }
    cmp_ok($found_tko, '>=', 1, "Backend marked as TKO in stats");
}

# Test 3: Verify TKO backend is skipped
{
    # Requests should still fail fast because backend is TKO
    my $start_time = time();
    print $ps "get tko_skip_test\r\n";
    my $response = <$ps>;
    my $duration = time() - $start_time;
    
    like($response, qr/SERVER_ERROR/, "TKO backend request fails");
    cmp_ok($duration, '<', 1.0, "TKO request fails quickly (< 1 second)");
}

# Test 4: Test TKO with disabled configuration
{
    # Test with disabled TKO backend (should not mark as TKO)
    print $ps "get disabled_test\r\n";
    my $response = <$ps>;
    like($response, qr/SERVER_ERROR/, "Disabled TKO backend fails normally");
}

# Test 5: Test quick backend (1 failure threshold)
{
    print $ps "get quick_fail\r\n";
    my $response = <$ps>;
    like($response, qr/SERVER_ERROR/, "Quick TKO backend fails");
    
    # Check stats increased
    print $ps "stats proxy\r\n";
    my $tko_count = 0;
    while (my $line = <$ps>) {
        last if $line =~ /^END/;
        if ($line =~ /STAT backend_marked_tko (\d+)/) {
            $tko_count = $1;
        }
    }
    cmp_ok($tko_count, '>=', 2, "Multiple backends marked as TKO");
}

# Test 6: Test dead backend (hard TKO)
{
    my $start_time = time();
    print $ps "get dead_test\r\n";
    my $response = <$ps>;
    my $duration = time() - $start_time;
    
    like($response, qr/SERVER_ERROR/, "Dead backend fails");
    cmp_ok($duration, '<', 5, "Hard TKO fails within reasonable time");
}

$p_srv->stop;

done_testing();