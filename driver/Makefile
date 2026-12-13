# SPDX-License-Identifier: GPL-3.0-or-later
# Mapple Metal driver (macOS build for tests: llvmpipe, and Panfrost on the vgpu mock).
# Needs ../mesa/out/macos (mesa/build.sh macos).
CC        = clang
MESA      = ../mesa/out/macos
MESA_CF   = $(filter-out -std=%,$(shell cat $(MESA)/cflags.txt))
MESA_LD   = $(shell cat $(MESA)/ldflags.txt)
CFLAGS    = -O1 -g -Wall -Wno-unused-function -Wno-four-char-constants -DVMG_HAVE_LLVMPIPE=1 $(MESA_CF) -I. -Iisa
OUT       = out/macos
C_SRC     = vmg_air.c vmg_screen.c vmg_exec.c vmg_bounds.c vmg_fold.c $(wildcard isa/*.c)
M_SRC     = vmg_formats.m
OBJ       = $(addprefix $(OUT)/,$(C_SRC:.c=.o) $(M_SRC:.m=.o))
HDR       = vmg.h vmg_internal.h vmg_llvm.h $(wildcard isa/*.h)

all: $(OUT)/libvmg.a $(OUT)/test_vmg $(OUT)/airnir

$(OUT)/%.o: %.c $(HDR)
	@mkdir -p $(dir $@)
	@$(CC) -std=gnu11 $(CFLAGS) -c $< -o $@

$(OUT)/%.o: %.m $(HDR)
	@mkdir -p $(dir $@)
	@$(CC) -fobjc-arc $(CFLAGS) -c $< -o $@

$(OUT)/libvmg.a: $(OBJ)
	rm -f $@
	@libtool -static -o $@ $(OBJ) 2>/dev/null

$(OUT)/test_vmg: tests/test_vmg.c $(OUT)/libvmg.a
	@$(CC) -std=gnu11 $(CFLAGS) $< $(OUT)/libvmg.a $(MESA_LD) -framework Foundation -framework Metal -o $@

test: $(OUT)/test_vmg
	$(OUT)/test_vmg llvmpipe
	VGPU_BACKEND=mock $(OUT)/test_vmg panfrost

clean:
	rm -rf out
.PHONY: all test clean

$(OUT)/airnir: tools/airnir.m $(OUT)/libvmg.a
	@$(CC) -fobjc-arc $(CFLAGS) $< $(OUT)/libvmg.a $(MESA_LD) -framework Foundation -framework Metal -o $@

# The Metal driver (Objective-C on vmg) as a dylib for tests, exporting TSMtlCreateDevice so metal-shim's tests
# run unchanged.
SHIM      = ../shim
M_DRV     = $(wildcard metal/*.m)
M_HDR     = metal/VMPrivate.h metal/TSLog.h vmg.h
OBJC      = -fobjc-arc -O1 -g -Wall -Wno-unused-function -Wno-deprecated-declarations -Imetal -DTS_SOURCE_DIR=\"$(abspath $(SHIM))\"
FRAMEWORKS = -framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework QuartzCore -framework CoreGraphics

$(OUT)/libMappleMetal.dylib: $(M_DRV) $(M_HDR) $(OUT)/libvmg.a
	@$(CC) $(OBJC) -dynamiclib -install_name @rpath/libMappleMetal.dylib $(M_DRV) $(OUT)/libvmg.a $(MESA_LD) $(FRAMEWORKS) -o $@

SHIM_TESTS = $(if $(wildcard $(SHIM)/tests),phase1 phase3 translate uploads)
$(OUT)/phase3: $(SHIM)/tests/phase2.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) -DTS_TRANSLATED -I$(SHIM)/src $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -framework Cocoa -o $@
$(OUT)/phase1 $(OUT)/translate $(OUT)/uploads: $(OUT)/%: $(SHIM)/tests/%.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) -I$(SHIM)/src $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -framework Cocoa -o $@

metal: $(OUT)/libMappleMetal.dylib $(addprefix $(OUT)/,$(SHIM_TESTS)) $(OUT)/compute $(OUT)/fbfetch $(OUT)/cafetch-replay $(OUT)/ca $(OUT)/isatest $(OUT)/bounds $(OUT)/rotation $(OUT)/ycbcr $(OUT)/rgb444 $(OUT)/mips $(OUT)/msaa $(OUT)/oom $(OUT)/pitch $(OUT)/passscale $(OUT)/storeaction $(OUT)/msaatile $(OUT)/foldtex $(OUT)/fnrefl $(OUT)/layerpace $(OUT)/binarchive $(OUT)/cmplqueue $(OUT)/texlayout $(OUT)/seedbump $(OUT)/planetest $(OUT)/xr $(OUT)/camfail
	@$(if $(SHIM_TESTS),:,echo "metal: $(SHIM)/tests is missing, phase1, phase3, translate and uploads not built")
test-metal: metal
	@for t in $(SHIM_TESTS); do echo "== $$t (llvmpipe)"; $(OUT)/$$t | tail -2 || exit 1; done
$(OUT)/compute: tests/compute.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/fbfetch: tests/fbfetch.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/cafetch-replay: tests/cafetch-replay.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/rotation: tests/rotation.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/ycbcr: tests/ycbcr.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/rgb444: tests/rgb444.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/mips: tests/mips.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/msaa: tests/msaa.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/planetest: tests/planetest.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/oom: tests/oom.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/camfail: tests/camfail.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/passscale: tests/passscale.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/texlayout: tests/texlayout.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/seedbump: tests/seedbump.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/storeaction: tests/storeaction.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/msaatile: tests/msaatile.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/foldtex: tests/foldtex.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/fnrefl: tests/fnrefl.m $(OUT)/fnrefl_shim.dylib $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -framework CoreImage -o $@
$(OUT)/fnrefl_shim.dylib: tests/fnrefl_shim.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) -dynamiclib $< -L$(OUT) -lMappleMetal -Wl,-rpath,@loader_path $(FRAMEWORKS) -o $@
$(OUT)/layerpace: tests/layerpace.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -framework QuartzCore -o $@
$(OUT)/binarchive: tests/binarchive.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/cmplqueue: tests/cmplqueue.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/xr: tests/xr.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/pitch: tests/pitch.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/bounds: tests/bounds.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
$(OUT)/ca: tests/ca.m $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) $< -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -framework ImageIO -framework CoreText -framework UniformTypeIdentifiers -o $@
# ISA compiler test cases (tests/isa_cases.m, also used by Viva Manager). On llvmpipe: `isatest -mode nir`.
$(OUT)/isatest: tests/isatest.m tests/isa_cases.m tests/isa_cases.h $(OUT)/libMappleMetal.dylib
	@$(CC) $(OBJC) tests/isatest.m tests/isa_cases.m -L$(OUT) -lMappleMetal -Wl,-rpath,@executable_path $(FRAMEWORKS) -o $@
