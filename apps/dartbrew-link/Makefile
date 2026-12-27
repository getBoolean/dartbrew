OUT := ../../out/dartbrew-link
ARM := $(DEVKITARM)/bin/arm-none-eabi-g++
PORT := $(DEVKITPRO)/portlibs/3ds
CTR := $(DEVKITPRO)/libctru
COMMON := -std=c++17 -O2 -Wall -Wextra -Werror -Isrc
FLAGS := $(COMMON) -D__3DS__ -march=armv6k -mtune=mpcore -mfpu=vfp -mfloat-abi=hard -mtp=soft \
  -ffunction-sections -fdata-sections -fno-rtti -fno-exceptions -isystem $(CTR)/include \
  -isystem $(PORT)/include -specs=3dsx.specs -Wl,--gc-sections -L$(PORT)/lib -L$(CTR)/lib
SERVER := src/server.cpp src/hash.cpp src/inflate.cpp src/fs_path.cpp
.PHONY: all test
all: $(OUT)/dartbrew-link.3dsx $(OUT)/return-probe.3dsx
$(OUT):
	mkdir -p $@
$(OUT)/dartbrew-link.elf: src/main.cpp $(SERVER) src/link.h src/inflate.h src/fs_path.h ../../runtime/ctr/source/rosalina.h Makefile | $(OUT)
	$(ARM) $(FLAGS) $(filter %.cpp,$^) -lmbedcrypto -lz -lctru -lm -o $@
$(OUT)/return-probe.elf: src/probe.cpp src/link.h ../../runtime/ctr/source/rosalina.h Makefile | $(OUT)
	$(ARM) $(FLAGS) $(filter %.cpp,$^) -lctru -lm -o $@
$(OUT)/%.3dsx: $(OUT)/%.elf $(CTR)/default_icon.png
	smdhtool --create "$*" "$*" dartbrew $(CTR)/default_icon.png $(OUT)/$*.smdh
	3dsxtool $< $@ --smdh=$(OUT)/$*.smdh
$(OUT)/host: test/host.cpp $(SERVER) src/link.h src/inflate.h src/fs_path.h ../../runtime/ctr/source/rosalina.h Makefile | $(OUT)
	$(CXX) $(COMMON) $(filter %.cpp,$^) -l:libcrypto.so.3 -l:libz.so.1 -o $@
test: $(OUT)/host $(OUT)/dartbrew-link.3dsx $(OUT)/return-probe.3dsx
	python3 -m unittest discover -s test -v
