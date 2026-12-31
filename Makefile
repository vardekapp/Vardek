# Swift Testing ships inside Xcode; with only Command Line Tools installed its
# framework lives outside the default search paths, so add them when Xcode is absent.
CLT_FRAMEWORKS := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_TESTLIB := /Library/Developer/CommandLineTools/Library/Developer/usr/lib

ifneq ($(and $(wildcard $(CLT_FRAMEWORKS)),$(findstring CommandLineTools,$(shell xcode-select -p))),)
TEST_FLAGS := -Xswiftc -F -Xswiftc $(CLT_FRAMEWORKS) \
	-Xlinker -F -Xlinker $(CLT_FRAMEWORKS) \
	-Xlinker -rpath -Xlinker $(CLT_FRAMEWORKS) \
	-Xlinker -rpath -Xlinker $(CLT_TESTLIB)
endif

.PHONY: run run-dev list-displays test run-daemon app release

test:
	swift test $(TEST_FLAGS) $(if $(FILTER),--filter $(FILTER)) $(TEST_ARGS)

run:            ## fullscreen on the Edge display (falls back to main)
	swift build --product EdgeDaemon
	swift run EdgeShell --development

run-dev:        ## windowed on display 0 for development without the panel
	swift build --product EdgeDaemon
	swift run EdgeShell --development --display 0 --windowed

list-displays:  ## print connected displays
	swift run EdgeShell --list-displays

run-daemon:     ## debug daemon with isolated Vardek Development data and Keychain
	swift build --product EdgeDaemon
	@echo "Daemon built. Start make run-dev or make run; the shell owns its private daemon session."

app:            ## assemble ad-hoc app; vendor signing required to run its production daemon
	./scripts/make-app.sh

release:        ## signed + notarized Vardek.zip/.dmg in dist/
	./scripts/make-release.sh

# Optional: your own targets.
-include Makefile.private
