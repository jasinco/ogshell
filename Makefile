# Builds the programs in cmd/, each only if something it is made of has changed.
# Needs fcft + pixman installed (pacman -S fcft).
#   make                      all of them, optimised
#   make ogbar                just one
#   make ogbar mode=debug     debug build
#   make run app=minibar args="..."   build one (default: ogbar) and run it
#   make clean                forget the programs
#   make thorvg-prebuilt      build deps/thorvg-prebuilt again, from the submodule
#   make thorvg=source        don't use it (first: rm build/libthorvg-1.a)
MAKEFLAGS += --no-builtin-rules
.SUFFIXES:

APPS := ogbar minibar oglaunch oglock
mode := release
app  := ogbar
args :=

ifeq ($(filter release debug,$(mode)),)
$(error mode is release or debug, not "$(mode)")
endif

# Odin's scratch memory comes in blocks of 4 MB, and what was used of one stays
# resident; there are three. Smaller ones are freed when more was needed.
# Not for oglock: a freed block is not wiped, the one that is kept is.
SMALL    := -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144
flags_of  = $(strip $(if $(filter debug,$(mode)),-debug,-o:speed) $(if $(filter oglock,$1),,$(SMALL)))

THORVG   := build/libthorvg-1.a
PLATFORM := $(shell uname -sm | tr ' ' -)
PREBUILT := deps/thorvg-prebuilt/$(PLATFORM)/libthorvg-1.a
AVX2     := $(shell grep -m1 -ow avx2 /proc/cpuinfo 2>/dev/null)
# the commit that the submodule should be on; "" without git
WANTED   := $(shell git ls-files -s deps/thorvg 2>/dev/null | cut -d' ' -f2)
thorvg   := prebuilt
usable   := $(and $(filter prebuilt,$(thorvg)),$(wildcard $(PREBUILT)),$(if $(filter Linux-x86_64,$(PLATFORM)),$(AVX2),yes),$(if $(WANTED),$(filter $(WANTED),$(shell cat deps/thorvg-prebuilt/COMMIT)),yes))

# a file in each submodule; ThorVG's only if we have to build it
MODULES    := deps/odin-wayland/wayland.odin deps/odin_delin/delin.odin deps/thorvg/meson.build
SUBMODULES := $(if $(usable),$(filter-out deps/thorvg/%,$(MODULES)),$(MODULES))
STATE      := build/make
ODIN       := $(shell odin version 2>&1)

.PHONY: all run clean thorvg-prebuilt FORCE
all: $(APPS)

# --- what each program is made of ---
#
# $(STATE)/<app>.mk is written after a build. DEPS: the sources, from the
# compiler. FILES: what was in their folders. HOW: the flags and the compiler.
# Tests are left out, and examples/, which only they load. New files in the folders, and another HOW, don't show in
# the times of DEPS, so they force a build.

files_in = $(sort $(filter-out %_test.odin,$(wildcard $(addsuffix *.odin,$(sort $(dir $(filter-out /%,$1)))))))
how_of   = $(call flags_of,$1) $(ODIN)
same     = $(and $(findstring x$1x,x$2x),$(findstring x$2x,x$1x))

define rules
-include $(STATE)/$1.mk
$1: $$(DEPS_$1) $(THORVG) | $(SUBMODULES)
$1: $$(if $$(and $$(call same,$$(HOW_$1),$$(call how_of,$1)),$$(call same,$$(FILES_$1),$$(call files_in,$$(DEPS_$1)))),,FORCE)
$$(DEPS_$1): # one that is gone means a build, not an error
endef
$(foreach a,$(APPS),$(eval $(call rules,$a)))

# The program gets the time at which its build started: a source saved during
# the build is newer. A failed build leaves the old program alone.
$(APPS):
	@mkdir -p $(STATE)
	@touch $(STATE)/$@.start
	odin build cmd/$@ -out:$(STATE)/$@ $(call flags_of,$@) -export-dependencies:make -export-dependencies-file:$(STATE)/$@.d
	@awk -v root='$(CURDIR)/' '{ for (i = 1; i <= NF; i++) { f = $$i; \
		if (index(f, root) == 1) f = substr(f, length(root) + 1); \
		if (f != "\\" && f !~ /:$$/ && f !~ /_test\.odin$$|^examples\//) print f } }' $(STATE)/$@.d | sort -u > $(STATE)/$@.deps
	@{ echo 'HOW_$@ := $(call how_of,$@)'; \
		echo "DEPS_$@ := $$(tr '\n' ' ' < $(STATE)/$@.deps)"; \
		echo "FILES_$@ := \$$(sort $$(grep -v '^/' $(STATE)/$@.deps | sed 's#[^/]*$$##' | sort -u | \
			while read -r d; do ls "$$d"*.odin; done | grep -v '_test\.odin$$' | tr '\n' ' '))"; } > $(STATE)/$@.mk
	@touch -r $(STATE)/$@.start $(STATE)/$@
	@mv -f $(STATE)/$@ $@

run: $(app)
	./$(app) $(args)

clean:
	rm -f $(APPS) $(foreach a,$(APPS),$(addprefix $(STATE)/$a,.start .d .deps .mk))

# --- dependencies ---

# ThorVG comes prebuilt for x86-64, or is built from the submodule: for others,
# for CPUs without AVX2 (it doesn't check at run time), and if the submodule is
# on another commit than the prebuilt one.
ifneq ($(usable),)
$(THORVG): $(PREBUILT)
	@mkdir -p $(@D)
	cp $< $@
else
$(THORVG): | $(SUBMODULES)
	$(build_thorvg)
	cp build/thorvg/src/libthorvg-1.a $@
endif

# CPU engine + C API only: svg + png loaders (icons; text is fcft's job),
# no threads/OpenMP.
# partial=false: with partial rendering, draw(clear=false) still clears the
# bounding box of every new shape, which breaks drawing in several passes.
define build_thorvg
meson setup build/thorvg deps/thorvg --buildtype=release \
		-Ddefault_library=static -Dstatic=true \
		-Dengines=cpu -Dloaders=svg,png -Dsavers= -Dbindings=capi \
		-Dthreads=false -Dextra= -Dtests=false -Db_pie=true -Dpartial=false \
		-Dsimd=$(if $(filter Linux-x86_64,$(PLATFORM)),$(if $(AVX2),true,false),true)
	ninja -C build/thorvg
endef

# After moving the submodule to another commit; commit both.
thorvg-prebuilt: | deps/thorvg/meson.build
	$(if $(filter Linux-x86_64,$(PLATFORM)),$(if $(AVX2),,$(error this CPU has no AVX2)))
	$(build_thorvg)
	@mkdir -p $(dir $(PREBUILT))
	strip --strip-debug -o $(PREBUILT) build/thorvg/src/libthorvg-1.a
	cp deps/thorvg/LICENSE deps/thorvg-prebuilt/LICENSE
	git -C deps/thorvg rev-parse HEAD > deps/thorvg-prebuilt/COMMIT

# only this one: the others may be on a commit you are working on
$(MODULES):
	flock Makefile git submodule update --init $(patsubst %/,%,$(@D))
