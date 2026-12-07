ARCH = -arch x86_64 -arch arm64 -mmacosx-version-min=14.0
CFLAGS = -O2 -std=c11 -Wall -Wextra -Werror -fstack-protector-strong -D_FORTIFY_SOURCE=2 $(ARCH)

all: yogafp-vhid

yogafp-vhid: yogafp-vhid.c
	$(CC) $(CFLAGS) -o $@ $< -framework ApplicationServices -framework Carbon -framework CoreFoundation -framework CoreGraphics
	codesign --force -s - $@

clean:
	rm -f yogafp-vhid
