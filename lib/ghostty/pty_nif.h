/* Zig defines _FORTIFY_SOURCE in optimized builds, and translate-c
   mistranslates the glibc wrappers it enables. */
#undef _FORTIFY_SOURCE

#if defined(__APPLE__)
#include <util.h>
#else
#include <pty.h>
#endif

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
