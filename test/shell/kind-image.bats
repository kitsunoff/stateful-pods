#!/usr/bin/env bats

setup() {
  export TRACE="$BATS_TEST_TMPDIR/trace"
  export ARCHIVE_DIR="$BATS_TEST_TMPDIR"
  export SAVE_PLATFORM_SUPPORTED=1
  export SAVE_STATUS=0
  export LOAD_STATUS=0
}

docker() {
  case "$*" in
    'image save --help')
      if [[ $SAVE_PLATFORM_SUPPORTED == 1 ]]; then
        printf '      --platform string   Platform to save\n'
      fi
      ;;
    'image save --platform linux/arm64 --output '*)
      printf 'save %s %s\n' "$4" "$7" >> "$TRACE"
      [[ $6 == "$ARCHIVE_DIR/"* ]] || return 9
      printf 'image archive\n' > "$6"
      return "$SAVE_STATUS"
      ;;
    *) return 99 ;;
  esac
}

kind() {
  case "$*" in
    'load image-archive '*)
      [[ $(<"$3") == 'image archive' ]] || return 9
      printf 'load archive %s\n' "$5" >> "$TRACE"
      ;;
    'load docker-image '*) printf 'load docker %s %s\n' "$3" "$5" >> "$TRACE" ;;
    *) return 99 ;;
  esac
  return "$LOAD_STATUS"
}

load_for_node() (
  rm() {
    [[ $1 == -f && $2 == -- ]] || return 98
    command rm "$@"
  }

  source "$BATS_TEST_DIRNAME/../../hack/lib-kind-image.sh" || return
  TMPDIR="$ARCHIVE_DIR" load_pulled_kind_image test-cluster linux/arm64 registry:2
)

@test "kind receives an archive for the node platform instead of a partial image index" {
  run load_for_node
  [ "$status" -eq 0 ]
  [ "$(<"$TRACE")" = $'save linux/arm64 registry:2\nload archive test-cluster' ]
  [ -z "$(compgen -G "$ARCHIVE_DIR/stateful-pods-kind-image.*")" ]
}

@test "older Docker keeps the original kind load command" {
  export SAVE_PLATFORM_SUPPORTED=0
  run load_for_node
  [ "$status" -eq 0 ]
  [ "$(<"$TRACE")" = 'load docker registry:2 test-cluster' ]
}

@test "an incomplete save fails without invoking kind or leaving an archive" {
  export SAVE_STATUS=42
  run load_for_node
  [ "$status" -eq 42 ]
  [ "$(<"$TRACE")" = 'save linux/arm64 registry:2' ]
  [ -z "$(compgen -G "$ARCHIVE_DIR/stateful-pods-kind-image.*")" ]
}

@test "a kind load failure propagates and the archive is cleaned up" {
  export LOAD_STATUS=43
  run load_for_node
  [ "$status" -eq 43 ]
  [ "$(<"$TRACE")" = $'save linux/arm64 registry:2\nload archive test-cluster' ]
  [ -z "$(compgen -G "$ARCHIVE_DIR/stateful-pods-kind-image.*")" ]
}
