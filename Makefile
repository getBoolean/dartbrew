# Native targets run in the Compose toolchain. Dart targets use the host SDK.
PACKAGES := $(patsubst packages/%/pubspec.yaml,%,$(wildcard packages/*/pubspec.yaml))
.PHONY: check-native link test-link test-runtime test-toolchain check-dart $(addprefix check-,$(PACKAGES))

check-native: test-link test-runtime test-toolchain

link:
	$(MAKE) -C apps/dartbrew-link all

test-link: link
	$(MAKE) -C apps/dartbrew-link test

test-runtime:
	$(MAKE) -C runtime/ctr host-test

test-toolchain:
	python3 -m unittest discover -s toolchain/test -v

check-dart: $(addprefix check-,$(PACKAGES))

$(addprefix check-,$(PACKAGES)): check-%:
	cd packages/$* && dart pub get --enforce-lockfile && dart analyze && dart format --output=none --set-exit-if-changed . && dart test

