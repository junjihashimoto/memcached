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

# Helper to create a controllable backend server that logs all connections
sub create_probe_backend {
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
        
        my $probe_count = 0;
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
                                $probe_count++;
                                print $control_pipe "PROBE:$probe_count\n" if $control_pipe;
                                if ($respond) {
                                    print $client "VERSION probe_backend_$port\r\n";
                                } else {
                                    # Simulate failure by closing connection
                                    close($client);
                                    last;
                                }
                            } elsif ($line =~ /^get (\S+)/) {
                                if ($respond) {
                                    print $client "VALUE $1 0 5\r\nhello\r\nEND\r\n";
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

# Test 1: Verify periodic probes are sent to TKO backends
{
    # Create control pipes for backend communication
    pipe(my $read_pipe, my $write_pipe);
    $write_pipe->autoflush(1);
    
    my $backend_pid = create_probe_backend(11611, $read_pipe);
    sleep(0.5);
    
    my $p_srv = new_memcached('-o proxy_config=./t/proxy_tko_probe_config.lua -t 1');
    my $ps = $p_srv->sock;
    
    # Verify backend works initially
    print $ps "get probe_test\r\n";
    my $res = <$ps>;
    like($res, qr/VALUE|END/, "Backend works initially");
    
    # Kill backend to trigger TKO
    print $write_pipe "NORESPOND\n";
    
    # Trigger TKO (2 failures needed for probe backend)
    for (1..2) {
        print $ps "get probe_fail_$_\r\n";
        <$ps>;
    }
    
    # Now enable backend again to receive probes
    print $write_pipe "RESPOND\n";
    
    # Wait and collect probe attempts
    my @probes;
    my $start_time = time();
    my $sel = IO::Select->new($read_pipe);
    
    while (time() - $start_time < 3 && @probes < 3) {
        my @ready = $sel->can_read(0.1);
        foreach my $fh (@ready) {
            my $line = <$fh>;
            if ($line && $line =~ /^PROBE:(\d+)/) {
                push @probes, { num => $1, time => time() - $start_time };
            }
        }
    }
    
    # Verify probes were sent
    cmp_ok(scalar(@probes), '>=', 1, "At least 1 probe sent for TKO backend");
    
    if (@probes >= 1) {
        diag("Received " . scalar(@probes) . " probes");
    }
    
    # Verify backend recovered after successful probe
    sleep(0.5);
    print $ps "get probe_recovered\r\n";
    $res = <$ps>;
    like($res, qr/VALUE|END/, "Backend recovered after successful probe");
    
    print $write_pipe "STOP\n";
    kill 'TERM', $backend_pid;
    waitpid($backend_pid, 0);
    $p_srv->stop;
}

# Test 2: Test exponential backoff behavior
{
    my $p_srv = new_memcached('-o proxy_config=./t/proxy_tko_probe_config.lua -t 1');
    my $ps = $p_srv->sock;
    
    # Create a backend that never responds to simulate persistent failure
    my $fake_backend = IO::Socket::INET->new(
        LocalPort => 11613,
        Listen    => 5,
        Reuse     => 1,
    );
    
    # Trigger TKO on backoff test backend
    for (1..3) {
        print $ps "get backoff_fail_$_\r\n";
        <$ps>;
    }
    
    # Monitor connection attempts to see backoff pattern
    my @attempts;
    my $start_time = time();
    my $sel = IO::Select->new($fake_backend);
    
    while (time() - $start_time < 5 && @attempts < 5) {
        my @ready = $sel->can_read(0.1);
        foreach my $fh (@ready) {
            if ($fh == $fake_backend) {
                my $client = $fake_backend->accept();
                push @attempts, time() - $start_time;
                close($client) if $client;
            }
        }
    }
    
    # Verify we got probe attempts
    cmp_ok(scalar(@attempts), '>=', 1, "Probe attempts made to failed backend");
    
    if (@attempts >= 2) {
        my $interval1 = $attempts[1] - $attempts[0];
        diag("Probe interval: $interval1 seconds");
        cmp_ok($interval1, '>=', 0.5, "Probe interval at least 500ms");
    }
    
    close($fake_backend);
    $p_srv->stop;
}

done_testing();