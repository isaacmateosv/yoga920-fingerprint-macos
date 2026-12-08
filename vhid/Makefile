ARCH = -arch x86_64 -arch arm64 -mmacosx-version-min=14.0
BASE = -O2 -Wall -Wextra -Werror -fstack-protector-strong -D_FORTIFY_SOURCE=2 $(ARCH)
CFLAGS = -std=c11 $(BASE)
OBJCFLAGS = -fobjc-arc $(BASE)

all: yogafp-vhid

yogafp-vhid: yogafp-vhid.c secure_target.m
	$(CC) $(CFLAGS) -c yogafp-vhid.c -o yogafp-vhid.o
	$(CC) $(OBJCFLAGS) -c secure_target.m -o secure_target.o
	$(CC) $(ARCH) -o $@ yogafp-vhid.o secure_target.o -framework AppKit -framework Security -framework ApplicationServices -framework Carbon -framework CoreFoundation -framework CoreGraphics
	rm -f yogafp-vhid.o secure_target.o
	codesign --force -s - $@

clean:
	rm -f yogafp-vhid yogafp-vhid.o secure_target.o
