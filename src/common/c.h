#include <sys/ioctl.h>
#include <termios.h>

#if defined(__linux__)
#include <linux/vt.h>
#include <linux/kd.h>
#include <linux/major.h>
#include <sys/sysmacros.h>
#elif defined(__FreeBSD__)
#include <sys/consio.h>
#include <sys/tty.h>
#endif
