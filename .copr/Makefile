.PHONY: srpm clean

outdir ?= $(CURDIR)
spec ?= szn.spec
VERSION ?= $(shell grep -m1 'version' build.zig.zon | sed -E 's/.*"([^"]+)".*/\1/')
NAME ?= szn

srpm:
	mkdir -p $(outdir)
	TMP_DIR=$$(mktemp -d /tmp/szn-srpm.XXXXXX); \
	tar --exclude='.git' \
	    --exclude='.hg' \
	    --exclude='.cache' \
	    --exclude='.zig-cache' \
	    --exclude='.mypy_cache' \
	    --exclude='.ruff_cache' \
	    --exclude='.trash' \
	    --exclude='.workbuddy-ai' \
	    --exclude='.claude' \
	    --exclude='zig-out' \
	    --exclude='dist' \
	    --exclude='tmux' \
	    --exclude='tools/unicode_cache' \
	    --exclude='*.tar.gz' \
	    --exclude='*.rpm' \
	    --transform 's,^\.,$(NAME)-$(VERSION),' \
	    -czf "$$TMP_DIR/$(NAME)-$(VERSION).tar.gz" . && \
	rpmbuild -bs \
	    --define "_sourcedir $$TMP_DIR" \
	    --define "_srcrpmdir $(outdir)" \
	    $(spec) && \
	rm -rf "$$TMP_DIR"

clean:
	rm -rf dist
