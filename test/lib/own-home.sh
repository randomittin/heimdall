# shellcheck shell=bash
# own-home.sh -- a suite that sources this runs in homes of its own, and is red when the person's own hmd folder changed meanwhile.
#
#   . "$REPO/test/lib/own-home.sh" || exit 1        # first: before the suite makes or starts anything
#
# WHY. hmd finds the folder of a person's records in three ways: HEIMDALL_HOME, HOME, and the account database (the choice about pairing by code is recorded in
# the account's own home too, whatever the environment says: bin/lib/hmd_pair_optin.py). A suite started on its own (`bash test/x.test.sh`) that sets only some of
# them writes the folder of the person who runs it: on 2026-12-30 app/inbox-seals and app/pair-optin.
#
# WHAT IT DOES. It starts the suite once more, with the same arguments, stdin and output, and with
#   HOME                      an empty folder under TMPDIR, removed afterwards
#   HEIMDALL_HOME             unset: hmd uses the .heimdall of the HOME a scenario has, this one or the scenario's own
#   HMD_TEST_CANONICAL_HOME   a stand-in for the account's own home, made the way hmd_pair_optin.py believes one
# When the suite has ended it compares the names and times of a person's records (@stores below: choices, approvals, trust, keys, seals) in the folders hmd would
# have used without this. A difference makes the suite red whatever its own result was, and is named; nothing there is opened, restored or removed. What running
# sessions keep writing there by themselves (app/sessions, ctx, ...) is not compared. In a sweep other suites run beside this one, so there nothing is compared:
# test/run-all.sh watches the account's home itself (its guarantee 10). A new kind of record per person belongs in @stores. Proof: test/own-home.test.sh.

if [ -n "${HMD_TEST_OWN_HOME:-}" ] && [ "${HOME:-}" = "$HMD_TEST_OWN_HOME/home" ]; then return 0; fi
if [ "${HMD_TEST_OWN_HOME_PID:-}" = "$PPID" ]; then   # started below, and yet another HOME: starting it again would not end
  echo "own-home: HOME is set to ${HOME:-nothing} when a shell starts (BASH_ENV?), so this suite has no home of its own and does not run" >&2; exit 1
fi

# shellcheck disable=SC2016  # the program is perl's
exec perl -e '
  use strict; use warnings;
  use Cwd (); use File::Find (); use File::Path (); use File::Temp (); use POSIX (); use Time::HiRes ();
  my @stores = qw(app/pair-optin app/relay-approved app/inbox-seals app/inbox-seals.lock app/inbox-answer.key repo-trust
                  context-sync.consent context-sync.told skills-config.json plugin-suggest.json ai-backend);
  my ($bash, @suite) = @ARGV;
  my $account = $ENV{HMD_TEST_ACCOUNT_HOME} || (getpwuid($<))[7];
  my (%known, @homes);
  for my $home ((map { "$_/.heimdall" } grep { defined && length } $account, $ENV{HOME}), $ENV{HEIMDALL_HOME}) {
    next unless defined $home && $home =~ m{^/};
    my $real = Cwd::abs_path($home) || $home;
    push @homes, $real unless $known{$real}++;
  }
  sub records {
    my %at;
    return \%at if defined $ENV{RUN_ALL_LEAK_FILE};
    for my $top (map { my $home = $_; map { "$home/$_" } @stores } @homes) {
      next unless Time::HiRes::lstat($top);
      File::Find::find({ no_chdir => 1, wanted => sub { my @s = Time::HiRes::lstat($_) or return; $at{$File::Find::name} = [ @s[1, 9] ] } }, $top);
    }
    return \%at;
  }

  my $dir = Cwd::abs_path(File::Temp::tempdir("hmd-own-home.XXXXXX", TMPDIR => 1));
  my $gone = sub { File::Path::remove_tree($dir, { error => \my $ignored }) };
  for (my $up = $dir; length $up; $up =~ s{/[^/]*$}{}) {
    next unless -e "$up/.git";
    $gone->();
    die "own-home: TMPDIR is inside the git work tree $up, and hmd believes no stand-in for the account home in one: set TMPDIR to a folder outside it\n";
  }
  for ("home", "account") { mkdir "$dir/$_", 0700 or die "own-home: cannot make $dir/$_: $!\n" }
  sysopen(my $mark, "$dir/account/.hmd-test-canonical-home", POSIX::O_WRONLY() | POSIX::O_CREAT() | POSIX::O_EXCL(), 0600) or die "own-home: cannot make the stand-in: $!\n";
  print $mark "a stand-in for the account own home, made by test/lib/own-home.sh for one suite\n";
  close $mark or die "own-home: cannot make the stand-in: $!\n";

  my $before = records();
  my $pid = fork;
  die "own-home: cannot start the suite: $!\n" unless defined $pid;
  if (!$pid) {
    $ENV{PYENV_ROOT} ||= "$ENV{HOME}/.pyenv" if defined $ENV{HOME} && -d "$ENV{HOME}/.pyenv";   # a pyenv python3 looks for itself under HOME
    delete $ENV{HEIMDALL_HOME};
    @ENV{qw(HMD_TEST_OWN_HOME_PID HMD_TEST_OWN_HOME HOME HMD_TEST_CANONICAL_HOME)} = (getppid(), $dir, "$dir/home", "$dir/account");
    exec { $bash } $bash, @suite or print STDERR "own-home: cannot start $bash: $!\n";
    POSIX::_exit(127);
  }
  my $stopped = 0;
  $SIG{INT} = sub { $stopped = 2 };                                                             # a terminal sends it to the suite as well
  for my $name (qw(TERM HUP)) { $SIG{$name} = sub { $stopped = $name eq "TERM" ? 15 : 1; kill $name, $pid } }
  1 while waitpid($pid, 0) < 0 && $!{EINTR};
  my $status = $? & 127 ? 128 + ($? & 127) : $? >> 8;
  $status = 128 + $stopped if $stopped && !$status;

  my $after = records();
  my @changes;
  for my $name (sort keys %{ { %$before, %$after } }) {
    my ($was, $is) = ($before->{$name}, $after->{$name});
    next if $was && $is && "@$was" eq "@$is";
    push @changes, sprintf("  %-8s %s   (%s)\n", !$was ? "new" : !$is ? "gone" : "changed", $name, POSIX::strftime("%Y-%m-%d %H:%M:%S", localtime(($is || $was)->[1])));
  }
  $gone->();
  if (@changes) {
    print "\nFAIL: a person\x27s own hmd folder changed while this suite ran, and no suite may reach it:\n", @changes,
      "Nothing there was opened, restored or removed. If you used hmd yourself at that moment, run the suite again.\n";
    $status ||= 1;
  }
  exit $status;
' -- "$BASH" "$0" "$@"
