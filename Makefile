IMAGE?=archlinux-x86-64
# Secure Boot: make prepare-img SECURE_BOOT=1  (keys: ./scripts/gen-mok.sh)
SECURE_BOOT?=0
MOK_KEY?=secureboot/MOK.key
MOK_CRT?=secureboot/MOK.crt
SB_EMBED_KEY?=1
# The "docker" builder of the Docker daemon in use: it sees the images loaded by the previous build
# (build-astroarch starts FROM the local base image). A docker-container builder, such as the one
# docker/setup-buildx-action creates in CI, does not, and would try to pull the base from Docker Hub.
# That builder is named after the Docker context: "default" on Linux, "desktop-linux" with Docker Desktop.
BUILDER?=$(shell docker context show 2>/dev/null || echo default)
BOARD?=pc

# Build arguments to use a fork of astroarch:
#   make prepare-img ASTROARCH_REPO=https://github.com/<you>/astroarch.git ASTROARCH_BRANCH=<branch>
ASTROARCH_REPO?=https://github.com/devDucks/astroarch.git
ASTROARCH_BRANCH?=main
ASTROARCH_RAW?=https://raw.githubusercontent.com/devDucks/astroarch/refs/heads/$(ASTROARCH_BRANCH)
# The commit ASTROARCH_BRANCH points to: when it moves, Docker runs astroarch_build.sh again instead of
# reusing the cached result of an older commit
ASTROARCH_REV?=$(shell git ls-remote $(ASTROARCH_REPO) refs/heads/$(ASTROARCH_BRANCH) 2>/dev/null | cut -f1)

# --- Builds (native x86-64: no QEMU, no binfmt) ---
.PHONY: build-base
build-base:
	docker buildx build \
	  --builder $(BUILDER) \
	  --platform linux/amd64 \
	  --pull \
	  -t $(IMAGE):latest \
	  -f dockerfiles/Dockerfile.base \
	  --target builder \
	  --load \
	  .

.PHONY: build-astroarch
build-astroarch: build-base
	docker buildx build \
	  --builder $(BUILDER) \
	  --build-arg BASE_IMAGE=$(IMAGE):latest \
	  --build-arg SECURE_BOOT=$(SECURE_BOOT) \
	  --build-arg ASTROARCH_REPO=$(ASTROARCH_REPO) \
	  --build-arg ASTROARCH_BRANCH=$(ASTROARCH_BRANCH) \
	  --build-arg ASTROARCH_RAW=$(ASTROARCH_RAW) \
	  --build-arg ASTROARCH_REV=$(ASTROARCH_REV) \
	  --platform linux/amd64 \
	  -t astroarch-x86-64:latest \
	  -f dockerfiles/Dockerfile.astroarch \
	  --target builder \
	  --load \
	  .

.PHONY: build-astroarch-rootfs
build-astroarch-rootfs: build-base
	docker buildx build \
	  --builder $(BUILDER) \
	  --build-arg BASE_IMAGE=$(IMAGE):latest \
	  --build-arg SECURE_BOOT=$(SECURE_BOOT) \
	  --build-arg ASTROARCH_REPO=$(ASTROARCH_REPO) \
	  --build-arg ASTROARCH_BRANCH=$(ASTROARCH_BRANCH) \
	  --build-arg ASTROARCH_RAW=$(ASTROARCH_RAW) \
	  --build-arg ASTROARCH_REV=$(ASTROARCH_REV) \
	  --platform linux/amd64 \
	  -t astroarch-x86-64-rootfs:latest \
	  -f dockerfiles/Dockerfile.astroarch \
	  --target astroarch-rootfs \
	  --load \
	  .

# The rootfs tarball written straight to ./rootfs.tar (--output type=local): no 10 GB image loaded
# into Docker and copied out of a container, so half the disk space (used by prepare-img and CI)
.PHONY: rootfs-tar
rootfs-tar: build-base
	docker buildx build \
	  --builder $(BUILDER) \
	  --build-arg BASE_IMAGE=$(IMAGE):latest \
	  --build-arg SECURE_BOOT=$(SECURE_BOOT) \
	  --build-arg ASTROARCH_REPO=$(ASTROARCH_REPO) \
	  --build-arg ASTROARCH_BRANCH=$(ASTROARCH_BRANCH) \
	  --build-arg ASTROARCH_RAW=$(ASTROARCH_RAW) \
	  --platform linux/amd64 \
	  -f dockerfiles/Dockerfile.astroarch \
	  --target astroarch-rootfs \
	  --output type=local,dest=rootfs-export \
	  .
	mv rootfs-export/astroarch-rootfs.tar rootfs.tar
	rmdir rootfs-export

.PHONY: create-rootfs-container
create-rootfs-container:
	@docker rm -f take >/dev/null 2>&1 || true   # left over by an interrupted run
	docker create --platform=linux/amd64 --name take astroarch-x86-64-rootfs:latest sh

.PHONY: copy-rootfs-tar
copy-rootfs-tar:
	docker cp take:/astroarch-rootfs.tar ./rootfs.tar
	docker rm -f take

# Which packages of packages.txt / packages-x86.txt exist for x86_64 (official repos + astromatto)
#   make check-packages ASTROARCH_DIR=../astroarch
.PHONY: check-packages
check-packages:
	@[ -d "$(ASTROARCH_DIR)" ] || { echo "Usage: make check-packages ASTROARCH_DIR=<path of the astroarch repository>"; exit 1; }
	docker run --rm --platform linux/amd64 \
	  -v $(CURDIR)/scripts:/scripts:ro -v $(abspath $(ASTROARCH_DIR)):/astroarch:ro \
	  archlinux:latest bash /scripts/check-packages.sh /astroarch

# --- Bootable image (BIOS + UEFI) ---
# build_img.sh alone, on an existing ./rootfs.tar (CI frees the Docker storage in between)
.PHONY: img
img: check-board
	SECURE_BOOT=$(SECURE_BOOT) MOK_KEY=$(MOK_KEY) MOK_CRT=$(MOK_CRT) SB_EMBED_KEY=$(SB_EMBED_KEY) \
	BOARD=$(BOARD) IMG=archlinux-$(BOARD)-x86_64.img bash ./scripts/build_img.sh

# Board profiles live in boards/<name>.conf (ESP size, kernel console). Add one by dropping in a
# new .conf file - no Makefile changes needed.
.PHONY: check-board
check-board:
	@[ -f boards/$(BOARD).conf ] || { echo "Unknown BOARD=$(BOARD) (no boards/$(BOARD).conf)"; exit 1; }

.PHONY: prepare-img
prepare-img: check-board rootfs-tar
	SECURE_BOOT=$(SECURE_BOOT) MOK_KEY=$(MOK_KEY) MOK_CRT=$(MOK_CRT) SB_EMBED_KEY=$(SB_EMBED_KEY) \
	BOARD=$(BOARD) IMG=archlinux-$(BOARD)-x86_64.img bash ./scripts/build_img.sh
