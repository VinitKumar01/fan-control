PREFIX ?= /usr/local

macfan: main.swift SMC.swift
	swiftc -O -warnings-as-errors -o $@ main.swift SMC.swift

# Installed root-owned so that nothing unprivileged can swap the binary you sudo.
install: macfan
	sudo install -d $(PREFIX)/bin
	sudo install -o root -g wheel -m 755 macfan $(PREFIX)/bin/macfan

uninstall:
	-sudo $(PREFIX)/bin/macfan auto
	sudo rm -f $(PREFIX)/bin/macfan

clean:
	rm -f macfan

.PHONY: install uninstall clean
