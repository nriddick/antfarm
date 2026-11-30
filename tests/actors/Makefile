# Ant Farm actor deterministic-interleaving and sustained-contention suite
ROOT := ../..
DFLAGS ?= -g -O1
DC ?= ldc2
TSAN_OPTIONS ?= history_size=7 halt_on_error=1
DEPS := $(wildcard *.d) $(wildcard $(ROOT)/antfarm/*.d) $(wildcard $(ROOT)/antfarm/actors/*.d)
INCLUDES := -I$(ROOT) -I.
LDC_VERSIONS := -d-version=AntfarmActorTestHooks -d-version=AntfarmMimallocV3 \
	-d-version=AntfarmMimallocStub
DMD_VERSIONS := -version=AntfarmActorTestHooks -version=AntfarmMimallocV3 \
	-version=AntfarmMimallocStub
LDC_REAL_VERSIONS := -d-version=AntfarmActorTestHooks \
	-d-version=AntfarmMimallocV3 -d-version=AntfarmMimallocReal
DMD_REAL_VERSIONS := -version=AntfarmActorTestHooks \
	-version=AntfarmMimallocV3 -version=AntfarmMimallocReal
MIMALLOC_SOURCE := $(ROOT)/third_party/mimalloc
MIMALLOC_BUILD := .build/mimalloc-v3.7.0
MIMALLOC_LIBRARY := $(MIMALLOC_BUILD)/libmimalloc.a
MIMALLOC_DEBUG_BUILD := .build/mimalloc-v3.7.0-debug
MIMALLOC_DEBUG_LIBRARY := $(MIMALLOC_DEBUG_BUILD)/libmimalloc-debug.a
MIMALLOC_TSAN_BUILD := .build/mimalloc-v3.7.0-tsan
MIMALLOC_TSAN_LIBRARY := $(MIMALLOC_TSAN_BUILD)/libmimalloc-debug.a
MIMALLOC_TSAN_CC ?= clang
# The secure instance (MI_SECURE=CHECKED, no static guard, symbols renamed
# afsec_) for antfarm.secure_allocation; scripts/build-mimalloc-secure.py.
MIMALLOC_SECURE_BUILD := .build/mimalloc-v3.7.0-secure
MIMALLOC_SECURE_LIBRARY := $(MIMALLOC_SECURE_BUILD)/libmimalloc-secure.a
MIMALLOC_SYSTEM_LIBS ?= -L-lpthread -L-lrt -L-latomic

.PHONY: all run run-tsan run-dmd run-mimalloc run-mimalloc-dmd \
	run-mimalloc-debug run-mimalloc-tsan death run-death run-death-dmd clean

all: actors_torture

actors_torture: $(DEPS)
	$(DC) $(DFLAGS) -i $(LDC_VERSIONS) $(INCLUDES) actors_torture.d -of=$@ -od=.obj-$@

run: actors_torture
	./actors_torture

# Child-process diagnostics (`actors_torture death`), built in debug and
# -release. Each row re-execs /proc/self/exe and checks the exit status and
# stderr, including each fatal site's exact message substring. The table in
# README.md lists covered sites and internal invariants without public probes;
# rows for version(assert)-only diagnostics print SKIP under -release.
actors_torture_release: $(DEPS)
	$(DC) $(DFLAGS) -release -i $(LDC_VERSIONS) $(INCLUDES) actors_torture.d -of=$@ -od=.obj-$@

death: run-death run-death-dmd

run-death: actors_torture actors_torture_release
	./actors_torture death
	./actors_torture_release death

run-death-dmd:
	dmd -g -checkaction=context -i $(DMD_VERSIONS) $(INCLUDES) actors_torture.d -of=actors_torture_dmd -od=.obj-dmd
	dmd -g -release -i $(DMD_VERSIONS) $(INCLUDES) actors_torture.d -of=actors_torture_dmd_release -od=.obj-dmd-rel
	./actors_torture_dmd death
	./actors_torture_dmd_release death

run-tsan:
	$(DC) -g -O1 -fsanitize=thread -i -d-version=TSan $(LDC_VERSIONS) $(INCLUDES) actors_torture.d -of=actors_torture_tsan -od=.obj-tsan
	TSAN_OPTIONS='$(TSAN_OPTIONS)' ./actors_torture_tsan

run-dmd:
	dmd -g -checkaction=context -i $(DMD_VERSIONS) $(INCLUDES) actors_torture.d -of=actors_torture_dmd -od=.obj-dmd
	./actors_torture_dmd

$(MIMALLOC_LIBRARY): $(MIMALLOC_SOURCE)/CMakeLists.txt
	cmake -S $(MIMALLOC_SOURCE) -B $(MIMALLOC_BUILD) \
		-DCMAKE_BUILD_TYPE=Release -DMI_OVERRIDE=OFF \
		-DMI_BUILD_SHARED=OFF -DMI_BUILD_STATIC=ON \
		-DMI_BUILD_OBJECT=OFF -DMI_BUILD_TESTS=OFF -DMI_OPT_ARCH=OFF
	cmake --build $(MIMALLOC_BUILD) --config Release \
		--target mimalloc-static --parallel

$(MIMALLOC_DEBUG_LIBRARY): $(MIMALLOC_SOURCE)/CMakeLists.txt
	cmake -S $(MIMALLOC_SOURCE) -B $(MIMALLOC_DEBUG_BUILD) \
		-DCMAKE_BUILD_TYPE=Debug -DMI_DEBUG=FULL -DMI_OVERRIDE=OFF \
		-DMI_BUILD_SHARED=OFF -DMI_BUILD_STATIC=ON \
		-DMI_BUILD_OBJECT=OFF -DMI_BUILD_TESTS=OFF -DMI_OPT_ARCH=OFF
	cmake --build $(MIMALLOC_DEBUG_BUILD) --config Debug \
		--target mimalloc-static --parallel

$(MIMALLOC_TSAN_LIBRARY): $(MIMALLOC_SOURCE)/CMakeLists.txt
	cmake -S $(MIMALLOC_SOURCE) -B $(MIMALLOC_TSAN_BUILD) \
		-DCMAKE_C_COMPILER=$(MIMALLOC_TSAN_CC) \
		-DCMAKE_BUILD_TYPE=Debug -DMI_DEBUG_TSAN=ON -DMI_OVERRIDE=OFF \
		-DMI_BUILD_SHARED=OFF -DMI_BUILD_STATIC=ON \
		-DMI_BUILD_OBJECT=OFF -DMI_BUILD_TESTS=OFF -DMI_OPT_ARCH=OFF
	cmake --build $(MIMALLOC_TSAN_BUILD) --config Debug \
		--target mimalloc-static --parallel

$(MIMALLOC_SECURE_LIBRARY): $(MIMALLOC_SOURCE)/CMakeLists.txt $(MIMALLOC_LIBRARY) $(ROOT)/scripts/build-mimalloc-secure.py
	python3 $(ROOT)/scripts/build-mimalloc-secure.py --source $(MIMALLOC_SOURCE) \
		--build-dir $(MIMALLOC_SECURE_BUILD) --fast-archive $(MIMALLOC_LIBRARY)

actors_torture_mimalloc: $(DEPS) $(MIMALLOC_LIBRARY)
	$(DC) $(DFLAGS) -i $(LDC_REAL_VERSIONS) $(INCLUDES) actors_torture.d \
		$(MIMALLOC_LIBRARY) $(MIMALLOC_SYSTEM_LIBS) -of=$@ -od=.obj-$@

run-mimalloc: actors_torture_mimalloc
	./actors_torture_mimalloc

run-mimalloc-dmd: $(DEPS) $(MIMALLOC_LIBRARY)
	dmd -g -checkaction=context -i $(DMD_REAL_VERSIONS) $(INCLUDES) actors_torture.d \
		$(MIMALLOC_LIBRARY) $(MIMALLOC_SYSTEM_LIBS) \
		-of=actors_torture_mimalloc_dmd -od=.obj-mimalloc-dmd
	./actors_torture_mimalloc_dmd

run-mimalloc-debug: $(DEPS) $(MIMALLOC_DEBUG_LIBRARY)
	$(DC) -g -O0 -i $(LDC_REAL_VERSIONS) $(INCLUDES) actors_torture.d \
		$(MIMALLOC_DEBUG_LIBRARY) $(MIMALLOC_SYSTEM_LIBS) \
		-of=actors_torture_mimalloc_debug -od=.obj-mimalloc-dbg
	./actors_torture_mimalloc_debug

run-mimalloc-tsan: $(DEPS) $(MIMALLOC_TSAN_LIBRARY)
	$(DC) -g -O1 -fsanitize=thread -i -d-version=TSan \
		$(LDC_REAL_VERSIONS) $(INCLUDES) actors_torture.d $(MIMALLOC_TSAN_LIBRARY) \
		$(MIMALLOC_SYSTEM_LIBS) -of=actors_torture_mimalloc_tsan -od=.obj-mimalloc-tsan
	TSAN_OPTIONS='$(TSAN_OPTIONS)' ./actors_torture_mimalloc_tsan

clean:
	rm -rf actors_torture actors_torture_release actors_torture_tsan \
		actors_torture_dmd actors_torture_dmd_release \
		actors_torture_mimalloc actors_torture_mimalloc_dmd \
		actors_torture_mimalloc_debug actors_torture_mimalloc_tsan *.o .obj-*
	rm -rf .build
