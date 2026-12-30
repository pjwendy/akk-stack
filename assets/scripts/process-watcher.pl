#!/usr/bin/perl

###############################
# Kills runaway processes
###############################
#
# A process is a runaway when its RECENT CPU use (measured from /proc between two looks, 5 s apart) stays over the
# threshold for the whole grace time. It used to be `ps -eo pcpu`, the average over the process's whole life: a zone
# that worked hard for hours (eq1's Great Divide in a three-hour Ring War, 30 Dec 2026) crossed 30% on average and was
# SIGKILLed with everyone in it, while a zone stuck in a loop since a minute ago went unnoticed. A zone is one game
# thread: a runaway zone pins one core near 100%, a busy one doesn't stay there for minutes, so zones get their own,
# higher threshold and longer grace.
#
# Settings (environment, from .env through docker-compose; defaults in brackets):
#   PROCESS_WATCHER_CPU [30]            % of one core, other processes
#   PROCESS_WATCHER_SECONDS [60]        how long over it before the kill, other processes
#   PROCESS_WATCHER_ZONE_CPU [95]       % of one core, zone processes (./zone ...)
#   PROCESS_WATCHER_ZONE_SECONDS [300]  how long over it before the kill, zone processes
#   PROCESS_WATCHER_IGNORE []           a regex of more processes to leave alone (e.g. navbuild)
#   PROCESS_WATCHER_DRY_RUN [0]         1: log what would be killed, kill nothing
#   PROCESS_WATCHER_INTERVAL [5]        seconds between looks
#   PROCESS_WATCHER_LOG [~/server/logs/process-kill.log: on the host's volume, so a recreated container keeps it]

use strict;
use warnings FATAL => 'all';
use POSIX ();
use Time::HiRes qw(time sleep);

my $cpu_threshold       = $ENV{PROCESS_WATCHER_CPU}          || 30;
my $seconds_before_kill = $ENV{PROCESS_WATCHER_SECONDS}      || 60;
my $zone_cpu_threshold  = $ENV{PROCESS_WATCHER_ZONE_CPU}     || 95;
my $zone_seconds        = $ENV{PROCESS_WATCHER_ZONE_SECONDS} || 300;
my $ignore              = $ENV{PROCESS_WATCHER_IGNORE}       // '';
my $dry_run             = $ENV{PROCESS_WATCHER_DRY_RUN}      || 0;
my $interval            = $ENV{PROCESS_WATCHER_INTERVAL}     || 5;
my $log                 = $ENV{PROCESS_WATCHER_LOG}
    || (-d "$ENV{HOME}/server/logs" ? "$ENV{HOME}/server/logs/process-kill.log" : "$ENV{HOME}/process-kill.log");
my $builtin_ignore      = qr/gcc|mysql|wget|unzip|node|go-build|tar|world|JetBrains|vscode|remote-dev-server|gzip/i;
my $ticks               = POSIX::sysconf(POSIX::_SC_CLK_TCK()) || 100;

my %last;     # pid -> [cpu ticks, when, start time]: the previous look
my %over;     # pid -> when it first went over its threshold (continuously since)

# [utime + stime in ticks, process start time] from /proc/<pid>/stat; the command name may hold spaces and parentheses
sub cpu_ticks {
    my ($pid) = @_;
    open(my $fh, '<', "/proc/$pid/stat") or return;
    my $stat = <$fh>;
    close($fh);
    return unless defined $stat && $stat =~ /\)\s(.*)$/s;
    my @f = split(' ', $1);    # $f[0] is field 3 (state): field n is $f[n - 3]
    return ($f[11] + $f[12], $f[19]);
}

sub cmdline {
    my ($pid) = @_;
    open(my $fh, '<', "/proc/$pid/cmdline") or return '';
    local $/;
    my $cmd = <$fh> // '';
    close($fh);
    $cmd =~ s/\0+$//;
    $cmd =~ s/\0/ /g;
    return $cmd;
}

sub is_zone { return $_[0] =~ m{(?:^|/)zone(?:\s|$)} }

sub look {
    my $now  = time();
    my %seen;
    opendir(my $dh, '/proc') or return;
    my @pids = grep { /^\d+$/ && $_ != $$ } readdir($dh);
    closedir($dh);

    foreach my $pid (@pids) {
        my ($cpu, $start) = cpu_ticks($pid);
        next unless defined $cpu;
        $seen{$pid} = 1;
        my $prev = $last{$pid};
        $last{$pid} = [$cpu, $now, $start];
        # a new process, or a pid reused by another one: no rate yet
        next unless $prev && $prev->[2] == $start && $now > $prev->[1];

        my $pct = 100 * ($cpu - $prev->[0]) / $ticks / ($now - $prev->[1]);
        my $cmd = cmdline($pid);
        next if $cmd eq '' || $cmd =~ $builtin_ignore || ($ignore ne '' && $cmd =~ /$ignore/i);
        my $zone      = is_zone($cmd);
        my $threshold = $zone ? $zone_cpu_threshold : $cpu_threshold;
        my $grace     = $zone ? $zone_seconds : $seconds_before_kill;

        if ($pct <= $threshold) {
            delete $over{$pid};
            next;
        }
        $over{$pid} //= $prev->[1];
        my $for = $now - $over{$pid};
        printf("%.1f%% for %ds -- %s %s\n", $pct, $for, $pid, $cmd);
        next if $for < $grace;

        my $what = $dry_run ? 'Would kill' : 'Killed';
        my $line = sprintf("%s [process-watcher] %s process [%s] [%s] for taking too much CPU time [%.2f%% for %ds, over %s%% for %ss]\n",
            scalar(localtime($now)), $what, $pid, $cmd, $pct, $for, $threshold, $grace);
        if (open(my $out, '>>', $log)) {
            print $out $line;
            close($out);
        }
        print $line;
        system("sudo", "kill", "-9", $pid) unless $dry_run;
        delete $over{$pid};
    }
    # forget processes that are gone
    foreach my $pid (keys %last) {
        next if $seen{$pid};
        delete $last{$pid};
        delete $over{$pid};
    }
}

while (1) {
    look();
    sleep($interval);
}
