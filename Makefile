TIMEOUT := $(if $(wildcard /usr/bin/timeout),/usr/bin/timeout,/opt/homebrew/bin/gtimeout)
VIEW := .build/BatchScript.swift Sources/FileProtection.swift Sources/Overview.swift Sources/Processes.swift Sources/DiskPanel.swift Sources/SpaceAlerts.swift
CORE := Sources/Host.swift Sources/Protection.swift Sources/Command.swift Sources/Reading.swift Sources/Control.swift Sources/SystemTool.swift Sources/MinuteHistory.swift
APP := .build/MacHost.app
BIN := $(APP)/Contents/MacOS/MacHost
# All Swift binaries share the same deployment target across test, build and Tart.
SWIFTC := $(TIMEOUT) -k 5 90 /usr/bin/swiftc -target arm64-apple-macosx15.0 -j 2 -module-cache-path .build/modules

.DELETE_ON_ERROR:
.PHONY: build test status
build: $(BIN)
	ln -sfn MacHost.app/Contents/MacOS/MacHost .build/machost
$(BIN): $(CORE) $(VIEW) Sources/App.swift Sources/Info.plist Sources/MacHost.icns Makefile
	mkdir -p $(dir $@)
	cp Sources/Info.plist $(APP)/Contents/
	mkdir -p $(APP)/Contents/Resources
	cp Sources/MacHost.icns $(APP)/Contents/Resources/
	$(SWIFTC) -parse-as-library $(CORE) $(VIEW) Sources/App.swift -o $@
	/usr/bin/codesign --force --sign - $(APP)
	/usr/bin/codesign --verify --strict $(APP)

# Keep the verifier in the signed binary. Never look up a script at runtime.
.build/BatchScript.swift: Sources/spinlab.py Makefile
	mkdir -p .build
	/usr/bin/python3 -I -B -c 'import pathlib; print("enum BatchScript { static let code = #\"\"\"\n" + pathlib.Path("Sources/spinlab.py").read_text() + "\n\"\"\"# }")' > $@

test: .build/tests build isolation .build/vm-guardian service
	/bin/sh -n Runner/enable.sh
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_runner.py
	$(MAKE) test-copy
	$(TIMEOUT) 15 /usr/bin/python3 -I -B Tests/test_spinlab.py
	$(TIMEOUT) 20 /usr/bin/python3 -I -B Tests/test_resources.py
	$(TIMEOUT) 20 /usr/bin/python3 -I -B Tests/test_retire.py
	$(TIMEOUT) 10 .build/tests
	$(TIMEOUT) 20 sh Tests/cli.sh
.build/tests: $(CORE) $(VIEW) Tests/FileTests.swift Tests/Tests.swift Makefile
	mkdir -p .build
	$(SWIFTC) -parse-as-library $(CORE) $(VIEW) Tests/FileTests.swift Tests/Tests.swift -o $@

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
	$(MAKE) -B service
	/bin/sh -n Tests/pressure.sh

# Install only runtime files beside the private policy, outside the source tree.
.PHONY: install-guard
install-guard:
	@test -f "$$HOME/dotfiles/data-guard/paths.json" || { echo "Missing private paths.json" >&2; exit 1; }
	/usr/bin/install -S -m 755 data-guard/guard.py data-guard/swift-shim "$$HOME/dotfiles/data-guard/"
