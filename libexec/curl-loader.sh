  # BEGIN brew-curl-ghd selection v1
  local ghd_config="${HOMEBREW_USER_CONFIG_HOME:-}/brew-curl-ghd.conf"
  local ghd_repo ghd_shim ghd_cli
  if [[ -n "${HOMEBREW_USER_CONFIG_HOME:-}" &&
        -z "${HOMEBREW_FORCE_BREWED_CURL:-}" && -z "${HOMEBREW_CURL_PATH:-}" &&
        -n "${HOMEBREW_SELECTED_TOOL_VERSION:-}" && -x "${HOMEBREW_SELECTED_TOOL:-}" &&
        -f "${ghd_config}" && ! -L "${ghd_config}" && -O "${ghd_config}" && -r "${ghd_config}" ]] &&
    { IFS= read -r ghd_repo && IFS= read -r ghd_shim && IFS= read -r ghd_cli; } <"${ghd_config}" &&
    [[ "${ghd_repo}" == /* && "${ghd_repo}" -ef "${HOMEBREW_REPOSITORY}" &&
       "${ghd_shim}" == /* && -f "${ghd_shim}" && -x "${ghd_shim}" &&
       ! "${ghd_shim}" -ef "${HOMEBREW_SELECTED_TOOL}" &&
       "${ghd_cli}" == /* && -f "${ghd_cli}" && -x "${ghd_cli}" ]]
  then
    export HOMEBREW_BREW_CURL_GHD_REAL_CURL="${HOMEBREW_SELECTED_TOOL}"
    export HOMEBREW_BREW_CURL_GHD_GHD="${ghd_cli}"
    HOMEBREW_SELECTED_TOOL="${ghd_shim}"
  fi
  # END brew-curl-ghd selection v1
