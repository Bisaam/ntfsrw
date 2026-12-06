# Shortcuts. The scripts do the real work.
.PHONY: all test install uninstall clean

all:
	./build.sh

test:
	tests/smoke.sh

install:
	./install.sh

uninstall:
	./uninstall.sh

clean:
	rm -rf build
