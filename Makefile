PREFIX ?= /usr
DESTDIR ?=
APP_ID = com.flufflinux.drives
BIN = flufflinux-drives
QMLTEST ?= /usr/lib/qt6/bin/qmltestrunner

.PHONY: build check ui-test install

build:
	cargo build --locked --release

check:
	cargo test --locked --release
	$(MAKE) ui-test

ui-test:
	QT_FORCE_STDERR_LOGGING=1 QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software $(QMLTEST) -input tests -style org.kde.desktop

install:
	install -Dm755 target/release/$(BIN) "$(DESTDIR)$(PREFIX)/bin/$(BIN)"
	install -Dm644 data/$(APP_ID).desktop "$(DESTDIR)$(PREFIX)/share/applications/$(APP_ID).desktop"
