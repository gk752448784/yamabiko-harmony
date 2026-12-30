#include <stdarg.h>
#include <stdio.h>

int __android_log_vprint(int prio, const char *tag, const char *fmt, va_list ap) {
    (void)prio;
    (void)tag;
    return vfprintf(stderr, fmt, ap);
}

int __android_log_write(int prio, const char *tag, const char *text) {
    (void)prio;
    (void)tag;
    return fprintf(stderr, "%s\n", text ? text : "");
}
