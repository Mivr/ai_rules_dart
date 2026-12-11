// The process launchd starts for the Mac mini's Actions runner. macOS grants disk access (here,
// to the external SSD the runner lives on) per responsible process: a launchd job's is the
// program launchd starts, and a child it spawns inherits it. So this binary, and only it, gets
// Full Disk Access; it spawns the runner's runsvc.sh as a child (not exec, which would make
// /bin/bash the responsible process), forwards stop signals to it, and exits with its status.
//
// Build and install: ops/mac-runner/install.sh.
// Usage: runner-launcher /path/to/runner/runsvc.sh
#include <errno.h>
#include <libgen.h>
#include <signal.h>
#include <string.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static pid_t child;

static void forward(int sig) {
  if (child > 0) kill(child, sig);
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s /path/to/runsvc.sh [args...]\n", argv[0]);
    return 2;
  }
  // runsvc.sh runs ./bin and ./externals: start it in its own directory. (launchd cannot chdir
  // there itself, it has no access to the SSD.)
  char dir[1024];
  strlcpy(dir, argv[1], sizeof dir);
  if (chdir(dirname(dir)) != 0) {
    perror("runner-launcher: chdir");
    return 1;
  }
  signal(SIGTERM, forward);
  signal(SIGINT, forward);
  signal(SIGHUP, forward);
  int err = posix_spawn(&child, argv[1], NULL, NULL, &argv[1], environ);
  if (err != 0) {
    fprintf(stderr, "runner-launcher: cannot start %s (error %d)\n", argv[1], err);
    return 1;
  }
  int status = 0;
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) {
      perror("runner-launcher: waitpid");
      return 1;
    }
  }
  return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
