#!/usr/bin/env perl

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/lib";
use MemcachedTest;
use IO::Socket qw(AF_INET SOCK_STREAM);
use IO::Select;
use Time::HiRes qw(time sleep);

if (!supports_proxy()) {
    plan skip_all => 'proxy not enabled';
    exit 0;
}

# Helper to create a backend that tracks version requests (health checks)
sub create_health_backend {
    my ($port, $control_pipe) = @_;
    my $pid = fork();
    if ($pid == 0) {
        my $server = IO::Socket::INET->new(
            LocalPort => $port,
            Listen    => 5,
            Reuse     => 1,
        ) or die "Cannot create backend on port $port: $!";
        
        my $sel = IO::Select->new();
        $sel->add($server);
        $sel->add($control_pipe) if $control_pipe;
        
        my $version_count = 0;
        my $running = 1;
        my $respond = 1;
        
        while ($running) {
            my @ready = $sel->can_read(0.1);
            foreach my $fh (@ready) {
                if ($control_pipe && $fh == $control_pipe) {
                    my $cmd = <$control_pipe>;
                    chomp $cmd if $cmd;
                    if ($cmd) {
                        if ($cmd eq 'STOP') {
                            $running = 0;
                            last;
                        } elsif ($cmd eq 'NORESPOND') {
                            $respond = 0;
                        } elsif ($cmd eq 'RESPOND') {
                            $respond = 1;
                        }
                    }
                } elsif ($fh == $server) {
                    my $client = $server->accept();
                    if ($client) {
                        while (my $line = <$client>) {
                            chomp $line;
                            if ($line =~ /^version/) {
                                $version_count++;
                                print $control_pipe "VERSION:$version_count\n" if $control_pipe;
                                if ($respond) {
                                    print $client "VERSION health_backend_$port\r\n";
                                } else {
                                    close($client);
                                    last;
                                }
                            } elsif ($line =~ /^get (\S+)/) {
                                if ($respond) {
                                    print $client "VALUE $1 0 6\r\nactive\r\nEND\r\n";
                                } else {
                                    close($client);
                                    last;
                                }
                            } elsif ($line =~ /^quit/) {
                                last;
                            }
                        }
                        close($client) if $respond;
                    }
                }
            }
        }
        exit(0);
    }
    return $pid;
}

# Test 1: Verify continuous health checks are sent to healthy backends
{
    pipe(my $read_pipe, my $write_pipe);
    $write_pipe->autoflush(1);
    
    my $backend_pid = create_health_backend(11711, $read_pipe);
    sleep(0.5);
    
    my $p_srv = new_memcached('-o proxy_config=./t/proxy_continuous_health_config.lua -t 1');
    my $ps = $p_srv->sock;
    
    # Verify backend works
    print $ps "get continuous_test\r\n";
    my $res = <$ps>;
    like($res, qr/VALUE.*active/, "Continuous health check backend works");
    
    # Collect health checks for 3 seconds
    my @health_checks;
    my $start_time = time();
    my $sel = IO::Select->new($read_pipe);
    
    while (time() - $start_time < 3) {
        my @ready = $sel->can_read(0.1);
        foreach my $fh (@ready) {
            my $line = <$fh>;
            if ($line && $line =~ /^VERSION:(\d+)/) {
                push @health_checks, { 
                    num => $1, 
                    time => time() - $start_time 
                };
            }
        }
    }
    
    # Verify health checks are being sent periodically
    cmp_ok(scalar(@health_checks), '>=', 1, "At least 1 health check in 3 seconds");
    
    if (@health_checks >= 1) {
        diag("Received " . scalar(@health_checks) . " health checks");
    }
    
    print $write_pipe "STOP\n";
    kill 'TERM', $backend_pid;
    waitpid($backend_pid, 0);
    $p_srv->stop;
}

# Test 2: Verify health checks detect backend failure
{
    pipe(my $read_pipe, my $write_pipe);
    $write_pipe->autoflush(1);
    
    my $backend_pid = create_health_backend(11711, $read_pipe);
    sleep(0.5);
    
    my $p_srv = new_memcached('-o proxy_config=./t/proxy_continuous_health_config.lua -t 1');
    my $ps = $p_srv->sock;
    
    # Backend should work initially
    print $ps "get continuous_fail\r\n";
    my $res = <$ps>;
    like($res, qr/VALUE/, "Backend works before failure");
    
    # Tell backend to stop responding (simulate failure)
    print $write_pipe "NORESPOND\n";
    
    # Wait for health check to detect failure
    sleep(2);
    
    # Backend should be marked as failed
    print $ps "get continuous_failed\r\n";
    $res = <$ps>;
    like($res, qr/SERVER_ERROR/, "Backend marked as failed by health check");
    
    # Check TKO stats
    print $ps "stats proxy\r\n";
    my $found_tko = 0;
    while (my $line = <$ps>) {
        last if $line =~ /^END/;
        if ($line =~ /STAT backend_marked_tko (\d+)/) {
            $found_tko = $1;
        }
    }
    cmp_ok($found_tko, '>=', 1, "Backend marked as TKO by health check");
    
    print $write_pipe "STOP\n";
    kill 'TERM', $backend_pid;
    waitpid($backend_pid, 0);
    $p_srv->stop;
}

done_testing();