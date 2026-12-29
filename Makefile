PREFIX ?= /usr
DESTDIR ?=
APP_ID = com.flufflinux.drives
BIN = flufflinux-drives
QMLTEST ?= /usr/lib/qt6/bin/qmltestrunner

.PHONY: build check ui-test stress-map check-locales install
.DEFAULT_GOAL := build

LRELEASE ?= /usr/lib/qt6/bin/lrelease
CATALOGS = $(patsubst data/i18n/%.ts,target/share/$(BIN)/translations/%.qm,$(wildcard data/i18n/drives_*.ts))

target/share/$(BIN)/translations/drives_%.qm: data/i18n/drives_%.ts data/i18n/storage_%.ts
	mkdir -p $(@D)
	$(LRELEASE) $^ -qm $@

build: $(CATALOGS)
	cargo build --locked --release

check:
	cargo test --locked --release
	$(MAKE) ui-test

ui-test:
	QT_FORCE_STDERR_LOGGING=1 QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software $(QMLTEST) -input tests -style org.kde.desktop
	# -style alone does not select the Qt Quick Controls style used by Drives.
	QT_QUICK_CONTROLS_STYLE=org.kde.desktop QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software \
		QT_FORCE_STDERR_LOGGING=1 $(QMLTEST) -input tests/tst_workspace.qml \
		Drives::test_create_partition Drives::test_partition_units Drives::test_partition_selection_and_sizes \
		Drives::test_partition_encryption_tpm Drives::test_partition_format_options Drives::test_filesystem_groups

LANGUAGE_TESTS = $(patsubst data/i18n/drives_%.ts,check-language-%,$(wildcard data/i18n/drives_*.ts))
.PHONY: check-languages $(LANGUAGE_TESTS)
check-languages: $(LANGUAGE_TESTS)

$(LANGUAGE_TESTS): check-language-%: target/share/$(BIN)/translations/drives_%.qm
	@set -e; locale=$$(awk '$$1=="$*"{print $$3}' data/i18n/locales.txt); \
	locale=$${locale:-$*}; suffix=$${locale#*@}; locale=$${locale%@*}.UTF-8; \
	case "$*" in sr_Latn|ca_valencia) locale=$$locale@$$suffix;; esac; \
	LC_ALL=$$locale LANGUAGE=$* QT_QUICK_CONTROLS_STYLE=org.kde.desktop \
	QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_FORCE_STDERR_LOGGING=1 \
	QT_QPA_PLATFORMTHEME=kde XDG_CURRENT_DESKTOP=KDE \
	$(QMLTEST) -input tests/tst_workspace.qml -translation $< Drives::test_localized_layout Drives::test_media_name_order

check-locales: $(CATALOGS)
	@set -e; for locale in de_DE ja_JP he_IL; do for scale in 1 1.25 1.5 2; do \
		lang=$${locale%_*}; echo "Testing $$locale at $$scale"; \
		LC_ALL=$$locale.UTF-8 LANGUAGE=$$lang QT_SCALE_FACTOR=$$scale \
		QT_QUICK_CONTROLS_STYLE=org.kde.desktop QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software \
		QT_FORCE_STDERR_LOGGING=1 QT_QPA_PLATFORMTHEME=kde XDG_CURRENT_DESKTOP=KDE \
		$(QMLTEST) -input tests/tst_workspace.qml -translation target/share/$(BIN)/translations/drives_$$lang.qm \
		Drives::test_localized_layout Drives::test_media_name_order; \
	done; done

stress-map:
	@set -e; for locale in en_US he_IL; do for scale in 1 1.25 1.5 2; do \
		echo "Testing partition map $$locale at $$scale"; \
		LC_ALL=$$locale.UTF-8 QT_SCALE_FACTOR=$$scale QT_QPA_PLATFORM=offscreen \
		QT_QUICK_BACKEND=software QT_FORCE_STDERR_LOGGING=1 QT_QPA_PLATFORMTHEME=kde \
		XDG_CURRENT_DESKTOP=KDE $(QMLTEST) -input stress -style org.kde.desktop; \
	done; done

install: $(CATALOGS)
	install -Dm644 -t "$(DESTDIR)$(PREFIX)/share/$(BIN)/translations" $(CATALOGS)
	install -Dm755 target/release/drives-ntfs-check "$(DESTDIR)$(PREFIX)/lib/flufflinux-drives/drives-ntfs-check"
	install -Dm755 target/release/drives-session "$(DESTDIR)$(PREFIX)/lib/flufflinux-drives/drives-session"
	install -Dm644 data/$(APP_ID).policy "$(DESTDIR)$(PREFIX)/share/polkit-1/actions/$(APP_ID).policy"
	install -Dm644 data/99-flufflinux-drives.rules "$(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/99-flufflinux-drives.rules"
	install -Dm644 data/80-flufflinux-drives-btrfs.rules "$(DESTDIR)$(PREFIX)/lib/udev/rules.d/80-flufflinux-drives-btrfs.rules"
	install -Dm755 target/release/drives-encrypt "$(DESTDIR)$(PREFIX)/lib/flufflinux-drives/drives-encrypt"
	install -Dm644 LICENSE.fluffinstall "$(DESTDIR)$(PREFIX)/share/licenses/$(BIN)/LICENSE.fluffinstall"
	install -Dm755 target/release/$(BIN) "$(DESTDIR)$(PREFIX)/bin/$(BIN)"
	install -Dm644 data/$(APP_ID).desktop "$(DESTDIR)$(PREFIX)/share/applications/$(APP_ID).desktop"
