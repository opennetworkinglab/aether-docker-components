# srsRAN-docker

This repository contains Dockerfiles to build Docker images for OCUDU, srsRAN
gNB, srsRAN UE, UERANSIM, and N3IWUE (the free5GC UE for non-3GPP access through
an N3IWF)

> [!IMPORTANT]
> srsRAN gNB support, and its related files and target, is expected to be
> removed in the near future as the project transitions to OCUDU.

## Build a single image

`DOCKER_TARGETS` selects the images to build. For example, the following builds
the OCUDU gNB image:

```bash
make docker-build DOCKER_TARGETS=ocudu DOCKER_REPOSITORY=aetherproject/ DOCKER_TAG=rel-1.1.1
```
