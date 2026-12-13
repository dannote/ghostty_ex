/* Zig defines _FORTIFY_SOURCE in optimized builds, and translate-c
   mistranslates the glibc wrappers it enables. */
#undef _FORTIFY_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
