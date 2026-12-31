# Build products belong on the Linux filesystem in an explicitly private path.
SDK ?=
DART_INCLUDE ?= $(if $(SDK),$(SDK)/runtime/include,$(shell dart_bin=$$(command -v dart 2>/dev/null); if [ -n "$$dart_bin" ]; then dart_real=$$(readlink -f "$$dart_bin"); echo "$$(dirname "$$(dirname "$$dart_real")")/include"; fi))
BUILD ?= $(or $(TMPDIR),/tmp)/dartbrew-ctr-host-test-$(shell id -u)
VM_BUILD ?=
NINJA_JOBS ?= 3
RUNTIME ?=
CXX ?= g++
OBJDUMP ?= /opt/devkitpro/devkitARM/bin/arm-none-eabi-objdump
TEST_TIMEOUT = timeout 20
HOST_FLAGS = -std=c++20 -Wall -Wextra -Werror -pthread -Isource
# Journal vectors shared with the host's verdict tests.
VERDICT_VECTORS = ../../packages/dartbrew/test/data/verdict_vectors.json
SOURCES = source/embedder.cc source/kernel_loader.cc source/kernel_slice.cc source/lifecycle.cc source/report.cc source/link.cc source/loader.cc source/keyboard.cc source/stdin_source.cc source/storage.cc source/vm_service.cc
# Host stand-ins for libctru that the SDK host tests compile SDK sources against.
SDK_FIXTURES = ../../toolchain/test
SDK_VM_FLAGS = -std=c++20 -D__3DS__ -DDEBUG
# Instructions the ARM11 cannot execute or that the runtime must not emit.
BANNED_MNEMONICS = sdiv|udiv|movw|movt|dmb|dsb|isb|ubfx|sbfx|bfi|bfc|rbit
# The ARM11 data memory barrier: mcr p15, 0, Rt, c7, c10, 5.
CP15_DMB = mcr[[:space:]]+15,[[:space:]]*0,[[:space:]]*r[0-9]+,[[:space:]]*cr7,[[:space:]]*cr10,[[:space:]]*\{5\}

.PHONY: host-test sdk-host-test loader-test channel-test barrier-check io-barrier-check host-vm build-dir check-sdk
build-dir:
	@mkdir -p -m 700 "$(BUILD)" && test ! -L "$(BUILD)" && test -d "$(BUILD)" && test -O "$(BUILD)" && chmod 700 "$(BUILD)"

check-sdk:
	@test -n "$(SDK)" || { echo "SDK must name the patched Dart SDK checkout" >&2; exit 1; }

# Launcher tests that need only a host C++ compiler.
host-test: build-dir loader-test
	$(CXX) $(HOST_FLAGS) test/lifecycle_test.cc source/lifecycle.cc -o "$(BUILD)/lifecycle_test"
	$(TEST_TIMEOUT) "$(BUILD)/lifecycle_test"
	$(CXX) $(HOST_FLAGS) test/isolate_context_test.cc -o "$(BUILD)/isolate_context_test"
	$(TEST_TIMEOUT) "$(BUILD)/isolate_context_test"
	$(CXX) $(HOST_FLAGS) test/resource_limits_test.cc -o "$(BUILD)/resource_limits_test"
	$(TEST_TIMEOUT) "$(BUILD)/resource_limits_test"
	$(CXX) $(HOST_FLAGS) test/report_test.cc source/report.cc -o "$(BUILD)/report_test"
	$(TEST_TIMEOUT) "$(BUILD)/report_test" "$(VERDICT_VECTORS)"
	$(CXX) $(HOST_FLAGS) test/storage_test.cc source/storage.cc -o "$(BUILD)/storage_test"
	$(TEST_TIMEOUT) "$(BUILD)/storage_test"
	$(CXX) $(HOST_FLAGS) test/keyboard_test.cc source/keyboard.cc -o "$(BUILD)/keyboard_test"
	$(TEST_TIMEOUT) "$(BUILD)/keyboard_test"
	$(CXX) $(HOST_FLAGS) test/stdin_source_test.cc source/stdin_source.cc source/keyboard.cc -o "$(BUILD)/stdin_source_test"
	$(TEST_TIMEOUT) "$(BUILD)/stdin_source_test"
	$(CXX) $(HOST_FLAGS) -Itest/input_host test/input_test.cc -o "$(BUILD)/input_test"
	$(TEST_TIMEOUT) "$(BUILD)/input_test"
	$(CXX) $(HOST_FLAGS) test/kernel_loader_test.cc source/kernel_loader.cc -o "$(BUILD)/kernel_loader_test"
	$(TEST_TIMEOUT) "$(BUILD)/kernel_loader_test"
	$(CXX) $(HOST_FLAGS) test/kernel_slice_test.cc source/kernel_slice.cc -o "$(BUILD)/kernel_slice_test"
	$(TEST_TIMEOUT) "$(BUILD)/kernel_slice_test"
	$(CXX) $(HOST_FLAGS) -DCTR_HOST_NO_DART test/vm_service_test.cc source/vm_service.cc source/kernel_loader.cc -o "$(BUILD)/vm_service_test"
	$(TEST_TIMEOUT) "$(BUILD)/vm_service_test"

# Production ELF32 ARMv6K shared-object loader host test (compiled against real arm-none-eabi .so fixtures when devkitARM is present).
loader-test: build-dir
	$(CXX) $(HOST_FLAGS) test/loader_test.cc source/loader.cc -o "$(BUILD)/loader_test"
	@if [ -x /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc ]; then \
	  printf '#include <stdlib.h>\nextern int host_log(const char*);\nstatic int g = 7;\n__attribute__((constructor)) static void init_fn(void) { g += 10; }\n__attribute__((destructor)) static void fini_fn(void) { g -= 10; }\nint add(int a, int b) { return a + b; }\nint use_imports(int a, int b) { host_log("ok"); return a / b + g; }\n' > "$(BUILD)/sample_so.c" && \
	  printf '__thread int tls_var = 1;\nint get_tls(void) { return tls_var; }\n' > "$(BUILD)/tls_so.c" && \
	  printf 'int gnu_add(int a, int b) { return a + b; }\n' > "$(BUILD)/gnu_so.c" && \
	  printf 'int d_data = 40;\nstatic int g_d = 0;\n__attribute__((constructor)) static void init_d(void) { g_d += 10; }\n__attribute__((destructor)) static void fini_d(void) { g_d -= 10; }\nint d_val(void) { return d_data + g_d; }\n' > "$(BUILD)/libd_so.c" && \
	  printf 'extern int d_val(void); extern int d_data;\nstatic int g_b = 0;\n__attribute__((constructor)) static void init_b(void) { g_b += 10; }\n__attribute__((destructor)) static void fini_b(void) { g_b -= 10; }\nint b_val(void) { return d_val() + d_data + g_b + 2; }\n' > "$(BUILD)/libb_so.c" && \
	  printf 'extern int d_val(void);\nstatic int g_c = 0;\n__attribute__((constructor)) static void init_c(void) { g_c += 10; }\n__attribute__((destructor)) static void fini_c(void) { g_c -= 10; }\nint c_val(void) { return d_val() + g_c + 3; }\n' > "$(BUILD)/libc_dep_so.c" && \
	  printf 'extern int b_val(void); extern int c_val(void);\nstatic int g_a = 0;\n__attribute__((constructor)) static void init_a(void) { g_a += 10; }\n__attribute__((destructor)) static void fini_a(void) { g_a -= 10; }\nint a_val(void) { return b_val() + c_val() + g_a; }\n' > "$(BUILD)/liba_so.c" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/sample_so.c" -o "$(BUILD)/libsample.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/tls_so.c" -o "$(BUILD)/libtls.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,--hash-style=gnu -Wl,-z,max-page-size=0x1000 "$(BUILD)/gnu_so.c" -o "$(BUILD)/libgnu.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,-soname,libd.so -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/libd_so.c" -o "$(BUILD)/libd.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,-soname,libb.so -Wl,--no-as-needed -Wl,--allow-shlib-undefined -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/libb_so.c" -L"$(BUILD)" -ld -o "$(BUILD)/libb.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,-soname,libc_dep.so -Wl,--no-as-needed -Wl,--allow-shlib-undefined -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/libc_dep_so.c" -L"$(BUILD)" -ld -o "$(BUILD)/libc_dep.so" && \
	  /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc -marm -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft -fPIC -O2 -shared -nostdlib -Wl,-Bsymbolic -Wl,-soname,liba.so -Wl,--no-as-needed -Wl,--allow-shlib-undefined -Wl,--hash-style=sysv -Wl,-z,max-page-size=0x1000 "$(BUILD)/liba_so.c" -L"$(BUILD)" -lb -lc_dep -o "$(BUILD)/liba.so" && \
	  $(TEST_TIMEOUT) "$(BUILD)/loader_test" "$(BUILD)/libsample.so" "$(BUILD)/libtls.so" "$(BUILD)/libgnu.so" "$(BUILD)/liba.so"; \
	else \
	  if [ "$(REQUIRE_ARM_FIXTURES)" = "1" ]; then \
	    echo "REQUIRE_ARM_FIXTURES=1 but /opt/devkitpro/devkitARM/bin/arm-none-eabi-gcc is missing" >&2; \
	    exit 1; \
	  fi; \
	  $(TEST_TIMEOUT) "$(BUILD)/loader_test"; \
	fi

# dartbrew_channels C bridge input validation, payload forwarding, and send/shutdown concurrency test.
channel-test: build-dir
	@test -f "$(DART_INCLUDE)/dart_api_dl.h" || { echo "DART_INCLUDE ($(DART_INCLUDE)) does not contain dart_api_dl.h; set DART_INCLUDE or SDK" >&2; exit 1; }
	$(CC) -std=c11 -Wall -Wextra -Werror -pthread -I../../packages/dartbrew_channels/native -I"$(DART_INCLUDE)" \
	  -c ../../packages/dartbrew_channels/native/dartbrew_channel.c -o "$(BUILD)/dartbrew_channel.o"
	$(CXX) $(HOST_FLAGS) -I../../packages/dartbrew_channels/native -I"$(DART_INCLUDE)" \
	  test/channel_test.cc "$(BUILD)/dartbrew_channel.o" -o "$(BUILD)/channel_test"
	$(TEST_TIMEOUT) "$(BUILD)/channel_test"

# Host tests of launcher and SDK sources that need the patched SDK checkout.
sdk-host-test: check-sdk build-dir loader-test channel-test
	$(CXX) $(HOST_FLAGS) -I"$(SDK)/runtime/include" -c source/embedder.cc -o "$(BUILD)/embedder.o"
	$(CXX) $(HOST_FLAGS) -I"$(SDK)/runtime/include" -I"$(SDK)/third_party/boringssl/src/include" -c source/vm_service.cc -o "$(BUILD)/vm_service.o"
	$(CXX) $(HOST_FLAGS) -c source/kernel_slice.cc -o "$(BUILD)/kernel_slice.o"
	$(CXX) $(HOST_FLAGS) -O2 -I"$(SDK)/runtime" test/rounded_addition_test.cc \
	  "$(SDK)/runtime/vm/ctr_double_helpers.cc" -o "$(BUILD)/rounded_addition_test"
	$(TEST_TIMEOUT) "$(BUILD)/rounded_addition_test"
	# The dart:io event handler's poll set.
	$(CXX) $(HOST_FLAGS) -DDART_CTR_POLL_HOST_TEST -I"$(SDK)/runtime" test/eventhandler_host_test.cc \
	  "$(SDK)/runtime/bin/eventhandler_ctr_poll.cc" -o "$(BUILD)/eventhandler_host_test"
	$(TEST_TIMEOUT) "$(BUILD)/eventhandler_host_test"
	# The dart:io path model.
	$(CXX) $(HOST_FLAGS) -DDART_CTR_PATH_HOST_TEST -I"$(SDK)/runtime" test/path_host_test.cc \
	  "$(SDK)/runtime/bin/path_ctr.cc" -o "$(BUILD)/path_host_test"
	$(TEST_TIMEOUT) "$(BUILD)/path_host_test"
	# Synchronization and OS adapters.
	$(CXX) $(SDK_VM_FLAGS) -pthread -I$(SDK_FIXTURES)/ctr_sync_host -I"$(SDK)/runtime" \
	  "$(SDK)/runtime/platform/synchronization_ctr.cc" $(SDK_FIXTURES)/ctr_sync_host/test.cc \
	  -o "$(BUILD)/sync_test"
	$(TEST_TIMEOUT) "$(BUILD)/sync_test"
	$(CXX) $(SDK_VM_FLAGS) -pthread -DDART_DISABLE_TIMELINE -ffunction-sections -fdata-sections \
	  -I$(SDK_FIXTURES)/ctr_sync_host -I"$(SDK)/runtime" -I"$(SDK)/runtime/include" -I"$(SDK)" \
	  "$(SDK)/runtime/vm/os_ctr.cc" "$(SDK)/runtime/platform/synchronization_ctr.cc" \
	  $(SDK_FIXTURES)/ctr_sync_host/os_test.cc -Wl,--gc-sections -Wl,--wrap=clock_gettime \
	  -o "$(BUILD)/os_test"
	$(TEST_TIMEOUT) "$(BUILD)/os_test"
	# POSIX TLS key generation/ABA safety and getentropy bounds.
	$(CXX) $(SDK_VM_FLAGS) -pthread -DDART_DISABLE_TIMELINE -ffunction-sections -fdata-sections \
	  -I$(SDK_FIXTURES)/ctr_thread_host -I$(SDK_FIXTURES)/ctr_sync_host -I"$(SDK)/runtime" -I"$(SDK)/runtime/include" -I"$(SDK)" \
	  "$(SDK)/runtime/vm/os_ctr.cc" "$(SDK)/runtime/vm/os_thread_ctr.cc" \
	  "$(SDK)/runtime/platform/synchronization_ctr.cc" $(SDK_FIXTURES)/ctr_tls_host/test.cc \
	  -Wl,--gc-sections -o "$(BUILD)/tls_test"
	$(TEST_TIMEOUT) "$(BUILD)/tls_test"
	# Thread ownership; an unsupported TLS alignment must abort at the TLS boundary.
	$(CXX) $(SDK_VM_FLAGS) -pthread -DDART_DISABLE_TIMELINE -no-pie \
	  -I$(SDK_FIXTURES)/ctr_thread_host/stubs \
	  -I$(SDK_FIXTURES)/ctr_thread_host -I$(SDK_FIXTURES)/ctr_sync_host -I"$(SDK)/runtime" -I"$(SDK)/runtime/include" \
	  "$(SDK)/runtime/vm/os_thread_ctr.cc" "$(SDK)/runtime/platform/synchronization_ctr.cc" \
	  $(SDK_FIXTURES)/ctr_thread_host/test.cc -o "$(BUILD)/thread_test"
	$(TEST_TIMEOUT) "$(BUILD)/thread_test"
	$(TEST_TIMEOUT) "$(BUILD)/thread_test" creation-failure
	$(CXX) $(SDK_VM_FLAGS) -pthread -DDART_DISABLE_TIMELINE -no-pie -DCTR_TEST_TLS_ALIGNMENT=16 \
	  -I$(SDK_FIXTURES)/ctr_thread_host/stubs \
	  -I$(SDK_FIXTURES)/ctr_thread_host -I$(SDK_FIXTURES)/ctr_sync_host -I"$(SDK)/runtime" -I"$(SDK)/runtime/include" \
	  "$(SDK)/runtime/vm/os_thread_ctr.cc" "$(SDK)/runtime/platform/synchronization_ctr.cc" \
	  $(SDK_FIXTURES)/ctr_thread_host/test.cc -o "$(BUILD)/thread_tls_alignment_test"
	$(TEST_TIMEOUT) "$(BUILD)/thread_tls_alignment_test" 2> "$(BUILD)/thread_tls_alignment_test.stderr"; \
	  status=$$?; test $$status -eq 134 && grep -q __tdata_align "$(BUILD)/thread_tls_alignment_test.stderr" \
	  || { echo "unsupported TLS alignment was not rejected at the TLS boundary (exit $$status)" >&2; exit 1; }
	# Virtual memory and cache adapters.
	$(CXX) $(SDK_VM_FLAGS) -pthread -I$(SDK_FIXTURES)/ctr_memory_host -I$(SDK_FIXTURES)/ctr_sync_host \
	  -I"$(SDK)/runtime" \
	  "$(SDK)/runtime/vm/virtual_memory.cc" "$(SDK)/runtime/vm/virtual_memory_ctr.cc" \
	  "$(SDK)/runtime/vm/cpu_cache_ctr.cc" $(SDK_FIXTURES)/ctr_memory_host/test.cc \
	  -Wl,--wrap=memalign -Wl,--wrap=free -o "$(BUILD)/memory_test"
	$(TEST_TIMEOUT) "$(BUILD)/memory_test"
	# Native symbol resolver, under ASan and UBSan.
	$(CXX) -std=c++20 -fsanitize=address,undefined -fno-omit-frame-pointer -no-pie \
	  -I$(SDK_FIXTURES)/ctr_symbols_host -I"$(SDK)/runtime" \
	  "$(SDK)/runtime/vm/native_symbol_ctr.cc" $(SDK_FIXTURES)/ctr_symbols_host/test.cc \
	  $(SDK_FIXTURES)/ctr_symbols_host/image.S \
	  -D_start=ctr_test_image_start -D__bss_end__=ctr_test_image_end -o "$(BUILD)/symbols_test"
	$(TEST_TIMEOUT) "$(BUILD)/symbols_test"
	# Basename, built with the checkout's clang.
	"$(SDK)/buildtools/linux-x64/clang/bin/clang++" -I$(SDK_FIXTURES)/ctr_sync_host \
	  -std=c++20 -O2 -DNDEBUG -D__3DS__ -ffunction-sections -fdata-sections \
	  -I"$(SDK)/runtime" -I"$(SDK)" -Wall -Wextra -Werror -Wno-unused-parameter \
	  $(SDK_FIXTURES)/ctr_link_host/basename_test.cc \
	  "$(SDK)/runtime/platform/utils.cc" "$(SDK)/runtime/platform/utils_ctr.cc" \
	  -Wl,--gc-sections -o "$(BUILD)/basename_test"
	$(TEST_TIMEOUT) "$(BUILD)/basename_test"

define CHECK_BANNED_MNEMONICS
	@disassembly=$$(mktemp) && trap 'rm -f "$$disassembly"' EXIT && \
	  "$(OBJDUMP)" -d "$(1)" > "$$disassembly" && \
	  awk -F '\t' '$$3 ~ /^($(BANNED_MNEMONICS))/ { print "banned instruction " $$3 ": " $$0; found = 1 } \
	    END { exit found }' "$$disassembly" >&2 && \
	  $(2)
endef

# Fails when RUNTIME, a CTR runtime archive, contains an instruction the ARM11
# cannot execute or lacks the CP15 data memory barrier.
barrier-check:
	@test -f "$(RUNTIME)" || { echo "RUNTIME must name a runtime archive" >&2; exit 1; }
	$(call CHECK_BANNED_MNEMONICS,$(RUNTIME),{ grep -Eq '$(CP15_DMB)' "$$disassembly" || \
	  { echo "CP15 data memory barrier absent from $(RUNTIME)" >&2; exit 1; }; } && \
	  echo "PASS barrier-check $(RUNTIME)")

# Fails when IO_ARCHIVE (libdart_io.a including BoringSSL) contains an
# instruction the ARM11 cannot execute.
io-barrier-check:
	@test -f "$(IO_ARCHIVE)" || { echo "IO_ARCHIVE must name an I/O archive" >&2; exit 1; }
	$(call CHECK_BANNED_MNEMONICS,$(IO_ARCHIVE),echo "PASS io-barrier-check $(IO_ARCHIVE)")

# The host driver links the SDK embedder archive for the native dart:io backend.
host-vm: check-sdk build-dir
	@test -n "$(VM_BUILD)"
	"$(SDK)/buildtools/ninja/ninja" -C "$(VM_BUILD)" -j$(NINJA_JOBS) obj/runtime/bin/libdart_embedder_runtime_jit.a
	"$(SDK)/buildtools/linux-x64/clang/bin/clang++" -std=c++20 -Wall -Wextra -Werror -Wno-unused-parameter -pthread -rdynamic -static-libstdc++ \
	  -I"$(abspath source)" -I"$(SDK)/runtime" -I"$(SDK)/runtime/include" -I"$(SDK)/third_party/boringssl/src/include" \
	  "$(abspath test/host_vm_test.cc)" $(foreach src,$(SOURCES),"$(abspath $(src))") \
	  "$(VM_BUILD)/obj/runtime/bin/libdart_embedder_runtime_jit.a" -ldl -o "$(BUILD)/host_vm_test"
	"$(SDK)/buildtools/linux-x64/clang/bin/clang++" -std=c++20 -Wall -Wextra -Werror -pthread -static-libstdc++ \
	  -DCTR_LINK_POSIX_HOST -I"$(abspath source)" -I"$(SDK)/third_party/boringssl/src/include" \
	  "$(abspath test/link_tls_test.cc)" "$(abspath source/link.cc)" \
	  "$(VM_BUILD)/obj/runtime/bin/libdart_embedder_runtime_jit.a" -ldl -o "$(BUILD)/link_tls_test"
	$(TEST_TIMEOUT) "$(BUILD)/link_tls_test"
