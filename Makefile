IMAGE      ?= anyroot
TAG        ?= latest
PLATFORMS  ?= linux/amd64,linux/arm64
CLOUDFLARED_VERSION ?= 2026.12.0
GUEST_RELEASE ?= 3.21

.PHONY: build buildx push test shell clean

# 本机单架构构建（开发用）
build:
	docker build \
	  --build-arg CLOUDFLARED_VERSION=$(CLOUDFLARED_VERSION) \
	  --build-arg GUEST_RELEASE=$(GUEST_RELEASE) \
	  -t $(IMAGE):$(TAG) .

# 多架构构建（需要 buildx builder）
buildx:
	docker buildx build \
	  --platform $(PLATFORMS) \
	  --build-arg CLOUDFLARED_VERSION=$(CLOUDFLARED_VERSION) \
	  --build-arg GUEST_RELEASE=$(GUEST_RELEASE) \
	  -t $(IMAGE):$(TAG) --load=false .

push:
	docker buildx build \
	  --platform $(PLATFORMS) \
	  --build-arg CLOUDFLARED_VERSION=$(CLOUDFLARED_VERSION) \
	  --build-arg GUEST_RELEASE=$(GUEST_RELEASE) \
	  -t $(IMAGE):$(TAG) --push .

# 本地冒烟测试：空卷起容器 → apk 装包 → 重启 → 验证保留
test:
	./tests/smoke.sh

# 进容器宿主层（救援）
shell:
	docker run --rm -it -v anyroot-data:/data $(IMAGE):$(TAG) /usr/local/bin/guest-shell

clean:
	-docker volume rm -f anyroot-data
	-docker rmi -f $(IMAGE):$(TAG)
