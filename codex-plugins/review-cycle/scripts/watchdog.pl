#!/usr/bin/env perl
# review-cycle — run a command with a hard timeout.
#
#   perl watchdog.pl <timeout_s> <command> [args...]
#
# The command runs in its own process group. On timeout the whole group gets SIGTERM, then
# SIGKILL after 10 s, and the watchdog exits 142. If the watchdog itself gets TERM/INT/HUP
# (for example when the host kills the hook), it stops the group the same way and exits 143.
# Otherwise it exits with the command's status (128 + signal if the command was killed).
#
# The watchdog also leaves the hook's process group and stops the command when the hook that
# started it is gone: a host may kill the hook's whole group with SIGKILL, which no trap sees.
#
# A plain `alarm; exec` is not enough: the npm `codex` launcher can run the native binary as a
# child process (which then survives the alarm), and an inherited "ignore SIGALRM" disposition
# turns the alarm into a no-op.
use strict;
use warnings;
use POSIX ();

my $timeout = shift @ARGV;
die "usage: watchdog.pl <timeout_s> <command> [args...]\n"
  unless defined $timeout && $timeout =~ /^\d+$/ && $timeout > 0 && @ARGV;

my $parent = getppid();
setpgrp(0, 0);

my $pid = fork();
die "watchdog: fork failed: $!\n" unless defined $pid;

if ($pid == 0) {
  setpgrp(0, 0);
  $SIG{$_} = 'DEFAULT' for qw(ALRM TERM INT HUP);
  { no warnings "exec"; exec { $ARGV[0] } @ARGV; }
  print STDERR "watchdog: cannot run $ARGV[0]: $!\n";
  POSIX::_exit(127);
}
setpgrp($pid, $pid);   # also from the parent, so an early kill already finds the group

sub stop_group {
  my ($code, $why) = @_;
  print STDERR "\n[review-cycle watchdog] $why: stopping $ARGV[0] (process group $pid)\n";
  kill 'TERM', -$pid;
  for (1 .. 20) {
    last if waitpid($pid, POSIX::WNOHANG()) > 0;
    select(undef, undef, undef, 0.5);
  }
  kill 'KILL', -$pid;
  waitpid($pid, 0);
  POSIX::_exit($code);
}

$SIG{ALRM} = sub { stop_group(142, "timed out after ${timeout}s") };
for my $sig (qw(TERM INT HUP)) {
  $SIG{$sig} = sub { stop_group(143, "got SIG$sig") };
}
alarm $timeout;

# Poll rather than block, to notice that the hook is gone (we get re-parented).
my $status = 1 << 8;
while (1) {
  my $r = waitpid($pid, POSIX::WNOHANG());
  if ($r == $pid) { $status = $?; last; }
  last if $r == -1 && !$!{EINTR};
  stop_group(143, "the hook that started it is gone") if getppid() != $parent;
  select(undef, undef, undef, 0.5);
}
alarm 0;
exit(($status & 127) ? 128 + ($status & 127) : ($status >> 8));
