#!/usr/bin/env bash

load_pulled_kind_image() (
  local cluster=$1 platform=$2 image=$3 help archive

  help=$(docker image save --help) || return
  if [[ $help != *--platform* ]]; then
    kind load docker-image "$image" --name "$cluster"
    return
  fi

  # Docker's containerd store keeps the image index even when it only pulled
  # one platform. kind imports all platforms in the archive, so exporting the
  # unfiltered index makes it look for blobs that were never downloaded.
  archive=$(mktemp "${TMPDIR:-/tmp}/stateful-pods-kind-image.XXXXXX") || return
  trap 'rm --force -- "$archive"' EXIT
  docker image save --platform "$platform" --output "$archive" "$image" || return
  kind load image-archive "$archive" --name "$cluster"
)
