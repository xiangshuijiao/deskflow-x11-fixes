# Build dfguard.so -- the Deskflow X11 client-side modifier guard.
#
#   make            build dfguard.so
#   make install    build and install to ~/.local/lib/dfguard
#   make clean      remove build output

CC      ?= gcc
CFLAGS  ?= -O2 -Wall -Wextra
PREFIX  ?= $(HOME)/.local
LIBDIR  ?= $(PREFIX)/lib/dfguard

all: dfguard.so

dfguard.so: dfguard.c
	$(CC) -shared -fPIC $(CFLAGS) -o $@ $< -ldl -lpthread

install: dfguard.so
	install -d $(LIBDIR)
	install -m 755 dfguard.so $(LIBDIR)/dfguard.so
	@echo
	@echo "Installed $(LIBDIR)/dfguard.so"
	@echo "Enable it for the Flatpak build with:"
	@echo "  flatpak override --user \\"
	@echo "    --env=LD_PRELOAD=$(LIBDIR)/dfguard.so \\"
	@echo "    --env=DFGUARD_LOG=\$$HOME/.local/share/dfguard.log \\"
	@echo "    org.deskflow.deskflow"

clean:
	rm -f dfguard.so

.PHONY: all install clean
