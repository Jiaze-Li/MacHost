#include <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
int main(void) {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    puts(session ? "desktop" : "headless");
    return 0;
}
