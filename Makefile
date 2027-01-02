TIMEOUT := $(if $(wildcard /usr/bin/timeout),/usr/bin/timeout,/opt/homebrew/bin/gtimeout)
VIEW := .build/OperationsScript.swift Sources/Shared/SafeFile.swift Sources/DesignSystem.swift Sources/ProtectionSnapshot.swift Sources/AppShell.swift Sources/DiskPanelView.swift Sources/OverviewView.swift Sources/OperationsModel.swift Sources/AutomationBrowser.swift Sources/OperationsPage.swift Sources/AutomationPage.swift Sources/DesktopCard.swift Sources/Home.swift Sources/LocalFiles.swift .build/FileScript.swift Sources/ResourcePage.swift Sources/RetireSheet.swift Sources/ViewerInstall.swift .build/ResourceScript.swift ArchiveLock/Lock.swift Sources/FileProtection.swift Sources/Overview.swift Sources/Processes.swift Sources/DiskPanel.swift Sources/SpaceAlerts.swift Sources/JobAlerts.swift
CORE := Sources/Host.swift Sources/Protection.swift Sources/Command.swift Sources/Reading.swift Sources/Control.swift Sources/SystemTool.swift Sources/MinuteHistory.swift Sources/Runaway.swift
BIN := .build/machost
# All Swift binaries share the same deployment target across test, build and Tart.
SWIFTC := $(TIMEOUT) -k 5 90 /usr/bin/swiftc -target arm64-apple-macosx15.0 -j 2 -module-cache-path .build/modules

.DELETE_ON_ERROR:
.PHONY: build test status install sync
build: $(BIN)

# Compile a plain executable for tests, CLI and Tart. Never follow a legacy
# .build/machost symlink into an app bundle when rebuilding.
$(BIN): $(CORE) $(VIEW) Sources/App.swift Sources/Info.plist Sources/MacHost.icns Makefile
	mkdir -p .build
	@set -eu; tmp=$$(mktemp .build/viewer.XXXXXXXX); trap 'rm "$$tmp"' EXIT; \
	    $(SWIFTC) -parse-as-library $(CORE) $(VIEW) Sources/App.swift -o "$$tmp"; \
	    /usr/bin/codesign --verify --strict "$$tmp"; \
	    mv -fh "$$tmp" "$@"; trap - EXIT

install: $(BIN)
	$(BIN) install-viewer

# Explicit user action only. Never update a development checkout or run at login.
sync:
	@test "$$(git branch --show-current)" = main && test -z "$$(git status --porcelain || echo failed)" || { echo "需要干净的 main 分支"; exit 1; }
	$(TIMEOUT) 60 git fetch origin main
	git merge --ff-only FETCH_HEAD
	@test "$$(git rev-parse HEAD)" = "$$(git rev-parse FETCH_HEAD)" || { echo "本地有未推送提交，停止安装"; exit 1; }
	$(MAKE) test
	@test "$$(git rev-parse HEAD)" = "$$(git rev-parse FETCH_HEAD)" && test "$$(git branch --show-current)" = main && test -z "$$(git status --porcelain || echo failed)"
	$(MAKE) install

# Keep the verifier in the signed binary. Never look up a script at runtime.
.build/ResourceScript.swift: Sources/resources.py Makefile
	mkdir -p .build
	/usr/bin/python3 -I -B -c 'import pathlib; print("enum ResourceScript { static let code = #\"\"\"\n" + pathlib.Path("Sources/resources.py").read_text() + "\n\"\"\"# }")' > $@

.build/OperationsScript.swift: Sources/embed_operations.py Sources/automation.py Sources/lifecycle.py Sources/development.py Sources/migration.py Makefile
	mkdir -p .build
	/usr/bin/python3 -I -B Sources/embed_operations.py > $@

test: .build/test-freeze test-guards .build/tests $(BIN) .build/archive-lock isolation .build/vm-guardian runaway service
	/bin/sh -n Runner/enable.sh
	$(TIMEOUT) -k 2 60 /bin/sh Tests/update.sh
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_runner.py
	$(MAKE) test-copy
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_spinlab.py
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_freeze.py
	$(TIMEOUT) 15 .build/test-freeze
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_files.py
	$(TIMEOUT) 20 /usr/bin/python3 -I -B Tests/test_resources.py
	$(TIMEOUT) 240 /usr/bin/python3 -I -B Tests/test_traces.py
	$(TIMEOUT) 30 .build/tests
	$(TIMEOUT) 20 sh Tests/cli.sh
	$(TIMEOUT) 30 /usr/bin/python3 -I -B Tests/test_automation.py
	$(TIMEOUT) 30 /usr/bin/python3 -I -B Tests/test_lifecycle.py
	$(TIMEOUT) 40 /usr/bin/python3 -I -B Tests/test_development.py
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_migration.py
	$(TIMEOUT) 240 sh Tests/operations.sh
.build/tests: $(BIN) $(CORE) $(VIEW) Tests/FileTests.swift Tests/OperationsTests.swift Tests/Tests.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) $(VIEW) Tests/FileTests.swift Tests/OperationsTests.swift Tests/Tests.swift -o $@

status: $(BIN)
	$(TIMEOUT) 20 $(BIN) --status

.PHONY: isolation
isolation: .build/isolation
	$(TIMEOUT) -k 2 25 .build/isolation
.build/isolation: $(CORE) Tests/Isolation.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) Tests/Isolation.swift -o $@

.build/vm-guardian: $(CORE) Tests/VMGuardian.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) Tests/VMGuardian.swift -o $@

# Attribution tests on this machine only record what would be signalled.
.PHONY: runaway
runaway: .build/runaway
	$(TIMEOUT) -k 2 40 .build/runaway test
.build/runaway: $(CORE) Tests/Writers.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) Tests/Writers.swift -o $@

.PHONY: vm-kit
vm-kit:
	$(MAKE) -B build .build/isolation .build/vm-guardian
	/usr/bin/plutil -lint Tests/job.plist
	/bin/sh -n Tests/guest.sh
	/usr/bin/python3 -B Tests/tart.py --check

.PHONY: test-copy
test-copy:
	$(TIMEOUT) -k 2 20 /usr/bin/python3 -B Tests/test_tart.py

.PHONY: service
service: .build/guardian build .build/isolation
	$(TIMEOUT) 10 /bin/sh Tests/service.sh
.build/guardian: $(CORE) Service/Main.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) Service/Main.swift -o $@
	/usr/bin/codesign --force --sign - $@
	/usr/bin/codesign --verify --strict $@

.PHONY: pressure-kit
pressure-kit:
	$(MAKE) -B service .build/runaway
	/bin/sh -n Tests/pressure.sh
	/bin/sh -n Tests/runaway.sh

# The archive lock is a separate tool: root runs a copy of it, never this checkout.
.build/archive-lock: ArchiveLock/Lock.swift ArchiveLock/Freeze.swift ArchiveLock/FrozenRoot.swift ArchiveLock/FreezeSocket.swift ArchiveLock/main.swift Makefile
	mkdir -p .build
	$(SWIFTC) ArchiveLock/Lock.swift ArchiveLock/Freeze.swift ArchiveLock/FrozenRoot.swift ArchiveLock/FreezeSocket.swift ArchiveLock/main.swift -o $@

# Asks for the administrator once, uses one temporary folder and installs nothing.
.PHONY: test-lock
test-lock: .build/archive-lock
	sudo /usr/bin/python3 -I -B Tests/archive_lock_root.py
.build/FileScript.swift: Sources/files.py Makefile
	mkdir -p .build
	/usr/bin/python3 -I -B -c 'import pathlib; print("enum FileScript { static let code = #\"\"\"\n" + pathlib.Path("Sources/files.py").read_text() + "\n\"\"\"# }")' > $@

.build/DesktopGuard: Guards/DesktopGuard.swift Makefile
	mkdir -p .build
	$(SWIFTC) $< -o $@

.PHONY: test-guards
test-guards: .build/DesktopGuard .build/session
	$(TIMEOUT) 75 /usr/bin/python3 -IB -m unittest discover -s Tests -p guards.py

.build/session: Tests/headless.c
	mkdir -p .build
	$(TIMEOUT) 30 /usr/bin/clang -framework CoreGraphics $< -o $@

.build/test-freeze: Tests/FreezeStore.swift ArchiveLock/Lock.swift ArchiveLock/Freeze.swift ArchiveLock/FrozenRoot.swift ArchiveLock/FreezeSocket.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library Tests/FreezeStore.swift ArchiveLock/Lock.swift ArchiveLock/Freeze.swift ArchiveLock/FrozenRoot.swift ArchiveLock/FreezeSocket.swift -o $@
