/* Zig defines _FORTIFY_SOURCE in optimized builds, and translate-c
   mistranslates the glibc wrappers it enables. */
#undef _FORTIFY_SOURCE

#define _GNU_SOURCE 1

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
