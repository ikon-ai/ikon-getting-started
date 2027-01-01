#!/usr/bin/env bash
# IKON tool installer for macOS and Linux
#
#   curl -fsSL https://ikonai.com/install.sh | bash
#   curl -fsSL https://ikonai.com/install.sh | bash -s -- --machine
#
# Checks the .NET SDK, Node.js, Git and the IKON tool, installs whatever is missing or too old,
# signs you in and reinstalls the IKON tool packages. Run it again to repair an install, or to
# update the .NET SDK and Node.js that it put in your home folder.
#
# It also puts the installed programs on your PATH, adds the IKON plugin to your coding agents and, when you
# run it at a terminal, trusts a certificate for HTTPS on this computer. The first screen lists these changes.
#
# Options:
#   --machine      Install for every user with the system's installers, which needs administrator rights
#                  (sudo): apt, dnf, pacman or zypper on Linux, the official .pkg installers on macOS.
#                  Without it everything goes into your home folder and no administrator rights are
#                  needed, except for what only the Linux package manager provides: Git, and the ICU and
#                  libatomic libraries when they are missing. A run that uses the package manager also
#                  installs certutil, which trusting the HTTPS certificate needs.
#   --format json  One JSON event per line on stdout, everything else on stderr. Never prompts
#                  and never signs in.
#   --check        Only report what is installed.
#   --yes, -y      Do not ask before installing. Without a terminal the installer never asks.
#   --no-login     Do not sign in.
#   --tool-version <version>
#                  Install this version of the IKON tool rather than the latest. 'ikon install wsl'
#                  passes its own, so the tool in WSL matches the one on Windows.
#
# Nothing is installed until main is called on the last line, so a download that stops halfway installs nothing.

# bash started as sh has a BASH_VERSION too, but cannot run this script
if [ -z "${BASH_VERSION:-}" ] || shopt -oq posix; then
    echo "Run the installer with bash: curl -fsSL https://ikonai.com/install.sh | bash" >&2
    exit 1
fi
if [ -z "${HOME:-}" ]; then
    echo "HOME is not set, so the installer does not know where to install" >&2
    exit 1
fi

set -uo pipefail
# The IKON tool keeps no sign-in in a folder that other accounts can write to, and Ubuntu lets a person's group write
# to every new folder
umask go-w

# --- Versions -----------------------------------------------------------------------------------------

DOTNET_SDK_MAJOR="10"
DOTNET_SDK_VERSION="10.0.405"
NODE_MAJOR="26"
NODE_VERSION="26.15.1"

# The Apple developer teams that sign the macOS packages
MICROSOFT_TEAM="UBF8T346G9"
NODE_TEAM="HX7739G8FX"

# --- Locations of a per-user install ---------------------------------------------------------------

DOTNET_USER_ROOT="$HOME/.dotnet"
NODE_USER_ROOT="$HOME/.local/share/ikon"
DOTNET_TOOLS_DIR="$HOME/.dotnet/tools"
IKON_BIN_DIR="$HOME/.local/share/ikon/bin"

COMPONENTS="dotnet node git ikon"
AGENTS="claude codex agy"
# The agents 'ikon install skills' adds the IKON plugin to
PLUGIN_AGENTS="$AGENTS copilot"
START_PATH="$PATH"
JSON=false
INTERACTIVE=false
MACHINE=false
CHECK_ONLY=false
LOGIN=true
# Nothing is written to the shell's startup files before the person has said yes
PERSIST=false
TOOL_VERSION=""
IS_MAC=false
# This Linux's package manager, its install command, the options that stop its questions, and its package with certutil
PACKAGE_MANAGER=""
PACKAGE_INSTALL=""
PACKAGE_OPTIONS=""
CERTUTIL_PACKAGE=""
UPDATES=""
ADDED_PATHS=""
PROBLEM=""
FAILURE=""
LOG=""
KEEP_LOG=false
SAVE_OUTCOME=true
SUDO_ASKED=false
TEMP_DIR=""

main() {
    local yes=false replaced

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --machine) MACHINE=true ;;
            --format) shift; [[ "${1:-}" == "json" ]] || usage "--format takes json"; JSON=true ;;
            --format=json) JSON=true ;;
            --check) CHECK_ONLY=true ;;
            --yes|-y) yes=true ;;
            --no-login) LOGIN=false ;;
            --tool-version) shift; [[ -n "${1:-}" ]] || usage "--tool-version takes a version"; TOOL_VERSION="$1" ;;
            --tool-version=*) TOOL_VERSION="${1#--tool-version=}" ;;
            *) usage "Unknown option '$1'" ;;
        esac
        shift
    done

    setup_output
    detect_platform
    if is_root && [[ -n "${SUDO_USER:-}" && ! -O "$HOME" ]]; then
        # The files in this person's home folder would belong to root, and later updates would fail
        SAVE_OUTCOME=false
        fail "Run the installer without sudo. It asks for your password when it needs it"
    fi
    LOG="$(mktemp)" && TEMP_DIR="$(mktemp -d)" || fail "The installer cannot write to the temporary folder"

    # A global.json in the current folder could pin an SDK this machine does not have
    cd "$HOME" || fail "Cannot enter the home folder $HOME"
    export DOTNET_NOLOGO=1
    # The sign-in then leaves out its own next steps, which say_next prints
    export IKON_CALLER="${IKON_CALLER:-ikon-installer}"
    # Stops .NET's first run from making the development certificate, which asks for the keychain, in the middle
    # of the tool install. The certificate step at the end makes it
    export DOTNET_GENERATE_ASPNET_CERTIFICATE=false
    use_user_installs

    # --- Check what is installed ----------------------------------------------------------------

    logo
    say "IKON tool installer" "$BOLD"
    say ""
    detect_all
    if [[ "$CHECK_ONLY" == "true" ]]; then
        show_components
        finish false
    fi
    UPDATES="$(components_to_update)"
    show_components folders

    local missing="" id
    for id in $COMPONENTS; do
        [[ "$(status_of "$id")" == "ok" ]] || missing="$missing $id"
    done
    missing="${missing# }"
    # shellcheck disable=SC2086 # a word list on purpose: an empty array breaks `set -u` in bash 3.2
    emit "{\"event\":\"plan\",\"install\":$(json_array $missing),\"scope\":\"$([[ "$MACHINE" == "true" ]] && echo machine || echo user)\"}"

    say ""
    say "$(scope_line)" "$BOLD"
    say "The installer also $(other_changes)"
    replaced="$(replaced_programs)"
    [[ -z "$replaced" ]] || say "New terminals will use the new $replaced instead of what you have now"

    if [[ "$INTERACTIVE" == "true" && "$yes" != "true" ]]; then
        local question="Update the IKON tool" reply
        [[ -z "$missing" ]] || question="Install"
        if [[ "$LOGIN" == "true" ]] && ! has_sign_in_file; then
            question="$question and sign in"
        fi
        printf '%s? %b[y/n]%b: ' "$question" "$ACCENT" "$NC" >&3
        read -r reply < /dev/tty
        if [[ ! "$reply" =~ ^[Yy] ]]; then
            say "Cancelled. Nothing was installed"
            exit 1
        fi
    fi

    if [[ "$missing$UPDATES" =~ dotnet|node ]] && ! command -v curl > /dev/null 2>&1; then
        fail "The installer needs curl. Install it with $(package_command curl)"
    fi
    PERSIST=true
    # An earlier version of this installer made these folders without the umask above
    local folder
    for folder in "$HOME/.local" "$HOME/.local/share" "$NODE_USER_ROOT"; do
        [[ ! -O "$folder" ]] || chmod go-w "$folder"
    done
    use_user_installs
    say ""

    # --- Install the prerequisites ----------------------------------------------------------------

    # A failed .NET install ends the run, because the IKON tool runs on .NET. After a failed Node.js or Git
    # install the rest is still installed
    local reason
    for id in dotnet node git; do
        if [[ "$(status_of "$id")" == "ok" ]]; then
            continue
        fi
        step "$id" "start" "Installing $(name_of "$id")"
        PROBLEM=""
        if "install_$id"; then
            detect "$id"
            # An installer can end well without installing, as Microsoft's does on a full disk, and its output says why
            [[ "$(status_of "$id")" == "ok" ]] || show_log
            reason="$(name_of "$id") is still $(status_of "$id") after the install. $(version_error "$id")"
        else
            reason="$(name_of "$id") could not be installed${PROBLEM:+: $PROBLEM}"
        fi

        if [[ "$(status_of "$id")" == "ok" ]]; then
            step "$id" "done" "$(name_of "$id") $(version_of "$id") installed"
        elif [[ "$id" == "dotnet" ]]; then
            fail "$reason"
        else
            step "$id" "failed" "$reason"
            FAILURE="${FAILURE:-$reason}"
        fi
    done

    # --- Update what an earlier run installed -----------------------------------------------------
    # Not fatal: the older version still works

    for id in $UPDATES; do
        step "$id" "start" "Updating $(name_of "$id")"
        PROBLEM=""
        if "install_${id}_for_user" update && detect "$id" && [[ "$(components_to_update)" != *"$id"* ]]; then
            step "$id" "done" "$(name_of "$id") $(version_of "$id") installed"
        else
            step "$id" "warning" "$(name_of "$id") was not updated${PROBLEM:+: $PROBLEM}"
        fi
    done

    # --- The IKON tool: update, install, or reinstall ---------------------------------------------

    step ikon "start" "Installing the IKON tool"
    install_ikon_tool
    step ikon "done" "IKON tool $(tool_version ikon) installed"

    # --- The tool packages ------------------------------------------------------------------------
    # Signing in installs them. When somebody is signed in already, this run reinstalls them, which repairs a
    # broken install

    local signed_in=false
    if is_signed_in; then
        signed_in=true
        # The tool also reinstalls a broken package itself
        ikon_step packages "Reinstalling the IKON tool packages" "IKON tool packages reinstalled" \
            "The IKON tool packages could not be reinstalled. Run 'ikon self update' to try again" self update
    elif [[ "$LOGIN" == "true" && "$INTERACTIVE" == "true" ]]; then
        # The tool says what to do and whether it worked, as a block of its own
        say ""
        # For a coding agent the command only prints a link and exits 0, so the sign-in is checked too
        if ikon --disable-auto-update login < /dev/tty && is_signed_in; then
            signed_in=true
            say ""
        else
            step login "warning" "Not signed in. Run 'ikon login' to finish the install"
        fi
    else
        step packages "skipped" "Run 'ikon login' to sign in and finish the install"
    fi

    # --- The IKON plugin, which teaches the coding agents here to build IKON apps -----------------
    # Not fatal: an agent works without the plugin, and running 'ikon install skills' adds it later.
    # Running this installer again updates it

    if any_agent "$PLUGIN_AGENTS"; then
        ikon_step skills "Adding the IKON plugin to your coding agents" "IKON plugin added to your coding agents" \
            "The IKON plugin could not be added to every coding agent. Run 'ikon install skills' to try again" install skills
    fi

    # --- HTTPS development certificate for apps run locally ---------------------------------------

    if [[ "$signed_in" == "true" ]] && trusts_certificate; then
        ikon_step certificate "Trusting the HTTPS development certificate$([[ "$IS_MAC" != "true" ]] || echo " (macOS asks you for your password)")" \
            "HTTPS development certificate trusted" \
            "HTTPS development certificate not trusted. Run 'ikon install certificate' to try again" install certificate
    elif [[ "${CI:-}" == "true" ]]; then
        quietly dotnet dev-certs https || true
    fi

    detect_all
    for id in $COMPONENTS; do
        if [[ "$(status_of "$id")" != "ok" ]]; then
            say ""
            show_components
            break
        fi
    done
    if [[ -n "$FAILURE" ]]; then
        say ""
        say "Not finished: $FAILURE" "$BAD"
    elif [[ "$JSON" != "true" ]]; then
        say_next
    fi
    finish "$signed_in"
}

# --- Output: text for people, JSON events for programs ------------------------------------------

setup_output() {
    # Human text goes to fd 3: the terminal normally, stderr with --format json
    if [[ "$JSON" == "true" ]]; then
        exec 3>&2
    else
        exec 3>&1
    fi

    # The palettes of the IKON tool (ToolOutput.cs). A terminal that does not say it shows every color gets
    # the nearest of the 256
    ACCENT="" BRAND="" ATTENTION="" GOOD="" BAD="" BOLD="" DIM="" NC=""
    if [[ -t 3 ]]; then
        BOLD='\033[1m' DIM='\033[2m' NC='\033[0m'
        case "$(theme):${COLORTERM:-}" in
            light:truecolor | light:24bit)
                ACCENT='\033[38;2;179;16;90m' ATTENTION='\033[38;2;181;71;7m' GOOD='\033[38;2;5;118;71m' BAD='\033[38;2;179;34;24m' ;;
            light:*) ACCENT='\033[38;5;125m' ATTENTION='\033[38;5;130m' GOOD='\033[38;5;29m' BAD='\033[38;5;124m' ;;
            *:truecolor | *:24bit) ACCENT='\033[38;2;255;91;160m' ATTENTION='\033[93m' GOOD='\033[32m' BAD='\033[91m' ;;
            *) ACCENT='\033[38;5;205m' ATTENTION='\033[93m' GOOD='\033[32m' BAD='\033[91m' ;;
        esac
        BRAND='\033[38;5;161m'
        [[ "${COLORTERM:-}" != "truecolor" && "${COLORTERM:-}" != "24bit" ]] || BRAND='\033[38;2;219;23;110m'
    fi
    PROGRESS_PID=""
    trap clean_up EXIT

    # The terminal, not stdin: under `curl | bash` stdin is the script itself
    if [[ "$JSON" != "true" && "${CI:-}" != "true" && -t 3 ]] && (exec < /dev/tty) 2> /dev/null; then
        INTERACTIVE=true
    fi
}

# Also runs after Ctrl+C. Ends the output with an empty line, which sets the shell's prompt apart from it. Keeps the
# log when a message has told the person where it is
clean_up() {
    stop_progress
    printf '\n' >&3
    # Makes sudo ask again after the installer, when it asked during it
    [[ "$SUDO_ASKED" != "true" ]] || sudo -k
    [[ -z "$TEMP_DIR" ]] || rm -rf "$TEMP_DIR"
    [[ -z "$LOG" || "$KEEP_LOG" == "true" ]] || rm -f "$LOG"
}

# The IKON tool's theme, light or dark, in the order the tool reads it (ToolTheme)
theme() {
    local chosen="${IKON_THEME:-}" folder
    folder="$(data_folder)"
    if [[ -z "$chosen" && -n "$folder" && -f "$folder/theme.json" ]]; then
        chosen="$(grep -Eo '"(light|dark)"' "$folder/theme.json" | tr -d '"')" || true
    fi
    if [[ "$chosen" != "light" && "$chosen" != "dark" ]]; then
        case "${COLORFGBG:-}" in
            *";7" | *";15") chosen=light ;;
            *) chosen=dark ;;
        esac
    fi
    echo "$chosen"
}

# The IKON tool's data folder, or nothing in a sandbox, because a sandboxed run must not touch the user's real one
data_folder() {
    if [[ -n "${IKON_SANDBOX_ROOT:-}" ]]; then
        return 0
    elif [[ -n "${IKON_DATA_DIR:-}" ]]; then
        echo "$IKON_DATA_DIR/ikon"
    elif [[ "$(uname -s)" == "Darwin" ]]; then
        echo "$HOME/Library/Application Support/ikon"
    else
        echo "${XDG_DATA_HOME:-$HOME/.local/share}/ikon"
    fi
}

# The output follows the IKON tool's own (docs/specs/ikon-tool-design-spec.md, "Output design"): a green check
# mark before what finished, a pink mark before work under way, yellow for what the person has to look at, red
# for the error that ends the run, and pink for a command to type, which a message has in single quotes.
# say <text> [<style> [<mark> <style of the mark>]]
say() {
    stop_progress
    [[ -z "${3:-}" ]] || printf '%b%s%b ' "$4" "$3" "$NC" >&3
    printf '%b%s%b\n' "${2:-}" "$(with_commands "$1" "${2:-}")" "${2:+$NC}" >&3
}

# The text with each 'ikon ...' in it in the color of something to type, and then back in its style, $2
with_commands() {
    local rest="$1" out="" quote="'"
    while [[ -n "$ACCENT" && "$rest" == *"${quote}ikon "*"$quote"* ]]; do
        out="$out${rest%%"${quote}ikon "*}"
        rest="${rest#*"${quote}ikon "}"
        out="$out$(printf '%b' "$NC")$(highlight "ikon ${rest%%"$quote"*}")$(printf '%b' "$2")"
        rest="${rest#*"$quote"}"
    done
    printf '%s' "$out$rest"
}

emit() {
    if [[ "$JSON" == "true" ]]; then
        printf '%s\n' "$1"
    fi
}

# The IKON wordmark, with its O in the brand's pink
logo() {
    [[ -n "$NC" && "$(tput cols 2> /dev/null || echo 80)" -ge 40 ]] || return 0
    printf '\n%s%b%s%b%s\n%s%b%s%b%s\n%s%b%s%b%s\n%s%b%s%b%s\n\n' \
        "██   ██  ▄█▀  " "$BRAND" " ▄████▄ " "$NC" "   ██▄   ██" \
        "██   ██▄█▀    " "$BRAND" "██    ██" "$NC" "   ████▄ ██" \
        "██   ██▀█▄    " "$BRAND" "██    ██" "$NC" "   ██ ▀████" \
        "██   ██  ▀█▄  " "$BRAND" " ▀████▀ " "$NC" "   ██   ▀██" >&3
}

# Shows a line with the IKON tool's spinner until the next line is written. The installer waits for the program
# it runs, so a process of its own turns the spinner. A line that would wrap, and output that is not a terminal,
# get a mark that stands still
start_progress() {
    local columns
    columns="$(tput cols 2> /dev/null)" || columns=80
    if [[ -z "$NC" || $((${#1} + 3)) -gt "$columns" ]]; then
        say "$1" "" "⠋" "$ACCENT"
        return
    fi
    printf '%b⠋%b %s' "$ACCENT" "$NC" "$1" >&3
    (
        while true; do
            for frame in ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏ ⠋; do
                sleep 0.1
                printf '\033[?25l\r%b%s%b' "$ACCENT" "$frame" "$NC" >&3
            done
        done
    ) > /dev/null 2>&1 &
    PROGRESS_PID=$!
}

# Ends the spinner. Its line stays, for what is written under it, or goes with "clear", when the step's result
# takes its place
stop_progress() {
    [[ -n "$PROGRESS_PID" ]] || return 0
    kill "$PROGRESS_PID" 2> /dev/null
    wait "$PROGRESS_PID" 2> /dev/null
    PROGRESS_PID=""
    if [[ "${1:-}" == "clear" ]]; then printf '\r\033[2K\033[?25h' >&3; else printf '\033[?25h\n' >&3; fi
}

# One step of the install: start, done, skipped, warning or failed. fail() ends the run instead
step() {
    emit "{\"event\":\"step\",\"step\":\"$1\",\"state\":\"$2\",\"message\":$(json_str "$3")}"
    stop_progress clear
    case "$2" in
        "start") start_progress "$3" ;;
        "done") say "$3" "" "✓" "$GOOD" ;;
        "skipped") say "$3" "$DIM" ;;
        "warning") say "$3" "$ATTENTION" ;;
        *) say "$3" "$ATTENTION" "✗" "$ATTENTION" ;;
    esac
}

# A step that runs the IKON tool, and whose failure does not end the run:
# ikon_step <step> <start message> <done message> <warning> <the tool's arguments>
ikon_step() {
    local id="$1" finished="$3" warning="$4"
    step "$id" "start" "$2"
    shift 4
    if run ikon --disable-auto-update "$@"; then step "$id" "done" "$finished"; else step "$id" "warning" "$warning"; fi
}

# Says why something could not be done, and keeps it for the final result
problem() {
    PROBLEM="$1"
    say "$1" "$ATTENTION"
}

fail() {
    say "$1" "$BAD"
    emit "{\"event\":\"result\",\"ok\":false,\"message\":$(json_str "$1")}"
    save_outcome false false ""
    exit 1
}

# Saves the result, without its message or any path, in the tool's data folder. The IKON tool sends it
# once if this computer's user agrees to usage reports (tool_installed in docs/specs/platform-events-spec.md).
save_outcome() {
    local folder
    folder="$(data_folder)"
    [[ "$CHECK_ONLY" == "true" || "$SAVE_OUTCOME" != "true" || -z "$folder" ]] && return 0
    # If the folder cannot be written, only the report is lost. The install has already given its result.
    { mkdir -p -m 700 "$folder" &&
        printf '{"ok":%s,"code":null,"signedIn":%s,"components":[%s],"installer":"install-ikon.sh","finishedAt":"%s"}\n' \
            "$1" "$2" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$folder/install-outcome.json"; } 2> /dev/null || true
}

usage() {
    echo "$1. Options: --machine, --format json, --check, --yes, --no-login, --tool-version <version>" >&2
    exit 2
}

finish() {
    local ok=true components="" id
    for id in $COMPONENTS; do
        [[ "$(status_of "$id")" == "ok" ]] || ok=false
        components="$components,{\"component\":\"$id\",\"version\":$(json_str "$(version_of "$id")"),\"status\":\"$(status_of "$id")\"}"
    done
    # shellcheck disable=SC2086 # a word list on purpose, as in main
    emit "{\"event\":\"result\",\"ok\":$ok,\"signedIn\":$1,\"components\":[${components#,}],\"paths\":$(IFS=$'\n'; set -f; json_array $ADDED_PATHS),\"agents\":$(agents_json),\"message\":$(json_str "$FAILURE")}"
    save_outcome "$ok" "$1" "${components#,}"
    [[ "$ok" == "true" ]] && exit 0 || exit 1
}

# What to do next, laid out as the IKON tool's own Next blocks: a yellow heading and numbered steps
say_next() {
    local steps=() id i
    # The terminal the script was started from keeps the PATH it had
    for id in ikon dotnet node git; do
        on_path "$START_PATH" "$id" || { steps+=("Open a new terminal"); break; }
    done
    any_agent "$AGENTS" || steps+=("Install a coding agent: $(highlight "ikon agent list") shows how")
    steps+=("Make a folder for your IKON apps: $(highlight "mkdir ikon-apps && cd ikon-apps")")
    steps+=("Start your coding agent there and describe your app")

    say ""
    say "Next" "$ATTENTION"
    for i in "${!steps[@]}"; do
        say "  $((i + 1)). ${steps[i]}"
    done

    if [[ "$IS_MAC" != "true" ]] && ! command -v certutil > /dev/null 2>&1; then
        local install="install the package with certutil"
        [[ -z "$CERTUTIL_PACKAGE" ]] || install="run $(highlight "$(package_command "$CERTUTIL_PACKAGE")")"
        say ""
        say "To trust the HTTPS certificate in your browsers, $install and then run $(highlight "ikon install certificate")"
    fi
}

highlight() {
    printf '%b%s%b' "$ACCENT" "$1" "$NC"
}

# Whether a command is in one of the folders of a PATH value
on_path() (
    PATH="$1"
    hash -r
    command -v "$2" > /dev/null 2>&1
)

json_str() {
    if [[ -z "$1" ]]; then
        printf 'null'
        return
    fi
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/ }"
    s="${s//$'\r'/}"
    s="${s//$'\n'/ }"
    printf '"%s"' "$s"
}

json_array() {
    local out="" item
    for item in "$@"; do
        out="$out,$(json_str "$item")"
    done
    printf '[%s]' "${out#,}"
}

# Downloads over HTTPS only, also after a redirect
download() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$@"
}

# Joins words into a list such as "a, b and c"
join_words() {
    local out="" word
    while [[ $# -gt 1 ]]; do
        out="$out${out:+, }$1"
        shift
    done
    word="${1:-}"
    printf '%s' "$out${out:+ and }$word"
}

# Runs a program for a step. The step's own lines say what it did, so the program's output goes to the log, and
# with --format json to stderr, so stdout carries nothing but events
run() {
    if [[ "$JSON" == "true" ]]; then
        "$@" >&2
    else
        quietly "$@"
    fi
}

# Runs an installer with its output kept in a log
logged() {
    "$@" >> "$LOG" 2>&1
}

# Runs an installer the same way, and shows the end of the log when it fails
quietly() {
    logged "$@" && return 0
    local status=$?
    show_log
    return $status
}

show_log() {
    KEEP_LOG=true
    say "$(tail -n 20 "$LOG")" "$DIM"
    say "Full output: $LOG" "$DIM"
}

# Runs a program as root: directly when already root, through sudo otherwise. Without a person to
# type a password, only passwordless sudo will do.
as_root() {
    if is_root; then
        "$@"
    elif ! command -v sudo > /dev/null 2>&1; then
        problem "This step needs administrator rights, and sudo is not installed"
        return 1
    elif [[ "$INTERACTIVE" == "true" ]]; then
        # A spinner would write over sudo's question for the password
        sudo -n true 2> /dev/null || { stop_progress; SUDO_ASKED=true; }
        sudo "$@"
    else
        sudo -n "$@"
    fi
}

is_root() {
    [[ "$(id -u)" == "0" ]]
}

# --- Checking the components -----------------------------------------------------------------------

name_of() {
    case "$1" in
        dotnet) echo ".NET SDK" ;; node) echo "Node.js" ;; git) echo "Git" ;; ikon) echo "IKON tool" ;;
    esac
}

status_of() { local v="STATUS_$1"; echo "${!v:-missing}"; }
version_of() { local v="VERSION_$1"; echo "${!v:-}"; }

# The first version number a program prints about itself, or nothing when it does not run
tool_version() {
    local output
    command -v "$1" > /dev/null 2>&1 || return 0

    # Without the command line tools, macOS's /usr/bin/git opens an install dialog instead of answering
    if [[ "$1" == "git" && "$IS_MAC" == "true" && "$(command -v git)" == "/usr/bin/git" ]] &&
        ! xcode-select -p > /dev/null 2>&1; then
        return 0
    fi

    output="$("$1" --version 2> /dev/null)" || return 0
    if [[ "$1" == "dotnet" ]]; then
        dotnet_version dotnet
    else
        printf '%s\n' "$output" | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)*' | head -n 1
    fi
}

# The newest .NET SDK that the IKON tool can use. A newer major version does not count, because the tool does not
# run on it. Without a usable one this prints an older version, or nothing
dotnet_version() {
    "$1" --list-sdks 2> /dev/null | awk -v major="$DOTNET_SDK_MAJOR" '
        { split($1, part, ".") }
        part[1] == major { usable = $1 }
        part[1] + 0 > 0 && part[1] + 0 < major { older = $1 }
        END { print (usable != "" ? usable : older) }'
}

# Prints dotnet, node or both, when the copy in use came from this installer and is older than the version it installs
# now. Nothing else updates those copies, so they would miss security fixes
components_to_update() {
    if [[ "$(command -v dotnet)" == "$DOTNET_USER_ROOT/dotnet" ]] && [[ "$(status_of dotnet)" == "ok" ]] && is_older "$(version_of dotnet)" "$DOTNET_SDK_VERSION"; then
        echo dotnet
    fi
    if [[ "$(command -v node)" == "$NODE_USER_ROOT/node/bin/node" ]] && [[ "$(status_of node)" == "ok" ]] && is_older "$(version_of node)" "$NODE_VERSION"; then
        echo node
    fi
}

# Whether version $1 is lower than version $2, with three numbers in each
is_older() {
    local a b i
    IFS=. read -r -a a <<< "${1%%-*}"
    IFS=. read -r -a b <<< "$2"
    for i in 0 1 2; do
        [[ "${a[i]:-0}" -eq "${b[i]:-0}" ]] || { [[ "${a[i]:-0}" -lt "${b[i]:-0}" ]]; return; }
    done
    return 1
}

# Why a program does not answer: the first line of what it says, stack traces left out
version_error() {
    local output
    command -v "$1" > /dev/null 2>&1 || { echo "Open a new terminal and run the installer again"; return; }
    output="$( ("$1" --version) 2>&1)"
    printf '%s\n' "$output" | grep -v -e '^Process terminated' -e '^ *at ' -e '^ *$' | head -n 1
}

detect() {
    local id="$1" version status required=""
    version="$(tool_version "$id")"
    case "$id" in dotnet) required="$DOTNET_SDK_MAJOR" ;; node) required="$NODE_MAJOR" ;; esac
    if [[ -z "$version" ]]; then
        status=missing
    elif [[ -n "$required" && "${version%%.*}" -lt "$required" ]]; then
        status=outdated
    else
        status=ok
    fi
    printf -v "STATUS_$id" '%s' "$status"
    printf -v "VERSION_$id" '%s' "$version"
    emit "{\"event\":\"detect\",\"component\":\"$id\",\"version\":$(json_str "$version"),\"status\":\"$status\"}"
}

detect_all() {
    local id
    for id in $COMPONENTS; do
        detect "$id"
    done
}

# Lists the components. With "folders", one that is not ready gets the place it will be installed in
show_components() {
    local id state width=0
    for id in $COMPONENTS; do
        state="$(state_text "$id")"
        [[ ${#state} -le $width ]] || width=${#state}
    done
    for id in $COMPONENTS; do
        state="$(state_text "$id")"
        if [[ "$(status_of "$id")" == "ok" ]]; then
            state="$BOLD$state$NC"
            [[ "${1:-}" != "folders" || "$UPDATES" != *"$id"* ]] || state="$state  ${DIM}will be updated$NC"
            say "$(printf '%-10s %b' "$(name_of "$id")" "$state")" "" "✓" "$GOOD"
        else
            [[ "${1:-}" != "folders" ]] || state="$(printf '%-*s%b  %b%s' "$width" "$state" "$NC" "$DIM" "$(install_place "$id")")"
            say "$(printf '%-10s' "$(name_of "$id")") $state" "$ATTENTION" "!" "$ATTENTION"
        fi
    done
}

state_text() {
    local version
    version="$(version_of "$1")"
    if [[ "$(status_of "$1")" == "ok" ]]; then
        echo "$version"
    else
        echo "${version:+$version }$(status_of "$1")"
    fi
}

# Where a component will be installed: a folder, or the program that installs it
install_place() {
    local folder manager
    manager="$(node_version_manager)"
    case "$1:$MACHINE:$IS_MAC:$PACKAGE_MANAGER" in
        # The IKON tool is a .NET global tool, which every user has their own copy of
        ikon:*) folder="$DOTNET_TOOLS_DIR" ;;
        git:*:true:*) folder="with Apple's command line tools" ;;
        git:*) folder="with ${PACKAGE_MANAGER:-your package manager}" ;;
        dotnet:true:true:*) folder=/usr/local/share/dotnet ;;
        dotnet:true:false:?*) folder="with $PACKAGE_MANAGER" ;;
        dotnet:*) folder="$DOTNET_USER_ROOT" ;;
        node:true:true:*) folder=/usr/local ;;
        node:true:false:apt | node:true:false:dnf) folder="with $PACKAGE_MANAGER, from NodeSource's packages, which it adds to this computer" ;;
        node:true:false:pacman) folder="with pacman" ;;
        node:*) folder="$NODE_USER_ROOT/node" ;;
    esac
    [[ "$1" != "node" || -z "$manager" ]] || folder="with $manager, as its default version"
    [[ "$folder" != "$HOME"/* ]] || folder="~${folder#"$HOME"}"
    echo "$folder"
}

# Who the install is for and what rights it needs
scope_line() {
    local who="This install is for your user account only" needs=()
    if [[ "$MACHINE" == "true" ]]; then
        is_root && echo "This install is for every user. Only the root user gets the IKON tool" || echo "This install is for every user and needs administrator rights (sudo)"
        return
    elif is_root; then
        echo "This install is for the root user only${SUDO_USER:+. To install for yourself, run it without sudo}"
        return
    fi

    [[ "$(status_of git)" == "ok" ]] || needs+=("Git")
    if [[ "$IS_MAC" != "true" ]]; then
        [[ "$(status_of dotnet)" == "ok" ]] || has_library libicuuc || needs+=("ICU")
        [[ "$(status_of node)" == "ok" ]] || has_library libatomic || needs+=("libatomic")
        # package_install adds certutil to what it is asked for
        [[ ${#needs[@]} -eq 0 ]] || ! needs_certutil || needs+=("certutil")
    fi
    case "${#needs[@]}:$IS_MAC" in
        0:*) echo "$who and needs no administrator rights" ;;
        *:true) echo "$who. Git needs administrator rights" ;;
        1:*) echo "$who. ${needs[0]} needs administrator rights (sudo)" ;;
        *) echo "$who. $(join_words "${needs[@]}") need administrator rights (sudo)" ;;
    esac
}

has_library() {
    [[ "$(PATH="$PATH:/usr/sbin:/sbin" ldconfig -p 2> /dev/null)" == *"$1.so"* ]]
}

# The programs this person has in a version the IKON tool cannot use, and whose command a new one takes over
replaced_programs() {
    local names=() id
    [[ "$MACHINE" != "true" ]] || return 0
    for id in dotnet node; do
        [[ "$(status_of "$id")" != "ok" ]] && command -v "$id" > /dev/null 2>&1 || continue
        [[ "$id" != "node" || -z "$(node_version_manager)" ]] || continue
        names+=("$(name_of "$id")")
    done
    [[ ${#names[@]} -eq 0 ]] || join_words "${names[@]}"
}

# Trusting the certificate needs a person to approve it, the tool packages, which come with the sign-in, and on
# Linux certutil
trusts_certificate() {
    [[ "$INTERACTIVE" == "true" ]] && { [[ "$LOGIN" == "true" ]] || has_sign_in_file; } && { [[ "$IS_MAC" == "true" ]] || command -v certutil > /dev/null 2>&1; }
}

# What the run changes besides installing the components
other_changes() {
    local changes=("updates your PATH")
    if any_agent "$PLUGIN_AGENTS"; then
        changes+=("adds the IKON plugin to your coding agents")
    fi
    if trusts_certificate; then
        changes+=("trusts an HTTPS development certificate")
    fi
    join_words "${changes[@]}"
}

# Whether the tool's sign-in file, login.json in its data folder, is in any folder the tool may keep
# it in: IKON_DATA_DIR, the local application data folder (~/Library/Application Support on macOS,
# XDG_DATA_HOME or ~/.local/share on Linux), then the tool's fallbacks. Without it nobody is signed
# in. A sandboxed tool keeps its data under IKON_SANDBOX_ROOT, where only the tool knows the path,
# so this succeeds and the tool is asked
has_sign_in_file() {
    local folder
    [[ -n "${IKON_SANDBOX_ROOT:-}" ]] && return 0
    for folder in "${IKON_DATA_DIR:-}" "${XDG_DATA_HOME:-}" "$HOME/.local/share" "$HOME/Library/Application Support" \
        "${XDG_CONFIG_HOME:-}" "$HOME/.config" "$HOME"; do
        [[ -n "$folder" && -f "$folder/ikon/login.json" ]] && return 0
    done
    return 1
}

# Asks the tool only when its sign-in file exists, because the tool's first start takes several seconds
is_signed_in() {
    local status pattern='"state": *"(logged-in|renewal-failed)"'
    has_sign_in_file || return 1
    status="$(ikon --disable-auto-update status --format json 2> /dev/null)"
    [[ "$status" =~ $pattern ]]
}

# --- Coding agents, for the Next steps and IKON Desktop ----------------------------------------------

# On PATH, or in a folder an installer puts it in that this PATH may not include yet: Claude Code's own
# installer and 'ikon install' when npm's global folder is not writable
agent_installed() {
    command -v "$1" > /dev/null 2>&1 || [[ -x "$HOME/.local/bin/$1" || -x "$HOME/.ikon-toolchains/npm/bin/$1" ]]
}

# Whether one of the agents in the list $1 is installed
any_agent() {
    local id
    for id in $1; do
        agent_installed "$id" && return 0
    done
    return 1
}

claude_desktop_installed() {
    if [[ "$IS_MAC" == "true" ]]; then
        [[ -d /Applications/Claude.app || -d "$HOME/Applications/Claude.app" ]]
    else
        command -v claude-desktop > /dev/null 2>&1 || [[ -x /usr/bin/claude-desktop ]]
    fi
}

agents_json() {
    local out="" id
    for id in $AGENTS; do
        out="$out\"$id\":$(agent_installed "$id" && echo true || echo false),"
    done
    printf '{%s"claudeDesktop":%s}' "$out" "$(claude_desktop_installed && echo true || echo false)"
}

# --- Platform --------------------------------------------------------------------------------------

detect_platform() {
    [[ -n "$(cpu_arch)" ]] || fail "The installer does not support this processor ($(uname -m))"

    if [[ "$(uname -s)" == "Darwin" ]]; then
        IS_MAC=true
        return
    fi

    # .NET and Node.js publish no builds that run on a system with only musl. ldd names the C library the system uses.
    # Looking for musl's files would not work, because a glibc system can have musl installed too
    if [[ "$(ldd --version 2>&1)" == *musl* ]]; then
        fail "musl-based Linux (Alpine and similar) is not supported"
    fi

    # ID_LIKE places derivatives (Mint, Pop!_OS, Manjaro, Rocky, ...) in the family they share a
    # package manager with
    local id
    # shellcheck source=/dev/null
    for id in $(. /etc/os-release 2> /dev/null; echo "${ID:-} ${ID_LIKE:-}"); do
        case "$id" in
            debian|ubuntu) PACKAGE_MANAGER=apt PACKAGE_INSTALL="apt-get install" PACKAGE_OPTIONS="-y" CERTUTIL_PACKAGE=libnss3-tools ;;
            fedora|rhel|centos) PACKAGE_MANAGER=dnf PACKAGE_INSTALL="dnf install" PACKAGE_OPTIONS="-y" CERTUTIL_PACKAGE=nss-tools ;;
            arch) PACKAGE_MANAGER=pacman PACKAGE_INSTALL="pacman -S" PACKAGE_OPTIONS="--needed --noconfirm" CERTUTIL_PACKAGE=nss ;;
            suse|opensuse) PACKAGE_MANAGER=zypper PACKAGE_INSTALL="zypper install" PACKAGE_OPTIONS="--no-confirm" CERTUTIL_PACKAGE=mozilla-nss-tools ;;
            *) continue ;;
        esac
        return
    done
}

cpu_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo arm64 ;;
        x86_64|amd64) echo x64 ;;
    esac
}

# Installs packages as root. A run that asks for root anyway also installs certutil when it is missing, so that
# 'ikon install certificate' needs no administrator later. No run asks for root only for certutil
package_install() {
    if [[ -z "$PACKAGE_MANAGER" ]]; then
        problem "The installer does not know this Linux's package manager"
        return 1
    fi
    [[ "$PACKAGE_MANAGER" != "apt" ]] || quietly as_root apt-get update || return 1
    # shellcheck disable=SC2206 # word lists on purpose
    local install=(as_root env DEBIAN_FRONTEND=noninteractive $PACKAGE_INSTALL $PACKAGE_OPTIONS)
    quietly "${install[@]}" "$@" || return 1
    # An install of its own, so that its failure does not fail the packages the caller asked for
    ! needs_certutil || logged "${install[@]}" "$CERTUTIL_PACKAGE" || true
}

needs_certutil() {
    [[ -n "$CERTUTIL_PACKAGE" ]] && ! command -v certutil > /dev/null 2>&1
}

package_command() {
    [[ -n "$PACKAGE_MANAGER" ]] && echo "sudo $PACKAGE_INSTALL $1" || echo "your package manager"
}

# --- Paths -------------------------------------------------------------------------------------------

# The files the user's shell reads at start, where PATH changes have to go to outlive this script, one per line.
# Terminal.app starts login shells, which read .zprofile or .bash_profile; Linux terminals read .zshrc or .bashrc.
# A macOS app started from the Dock or Finder gets launchd's bare PATH, and an app that needs the person's PATH
# starts their shell itself: Claude Desktop as an interactive login shell, others as an interactive shell only,
# which reads .zshrc or .bashrc and not the profile. So on macOS the lines go in both. A Linux desktop session
# reads .profile when the person signs in, and its apps take their PATH from there, so on Linux the lines also go
# in .profile. A GNOME Wayland or Plasma session is started by the login shell, and zsh never reads .profile, so
# zsh's lines go in .zprofile on Linux too.
shell_profiles() {
    local shell="${SHELL##*/}" file login=.bash_profile
    case "$shell" in
        zsh) printf '%s\n' "${ZDOTDIR:-$HOME}/.zprofile" "${ZDOTDIR:-$HOME}/.zshrc" ;;
        bash)
            if [[ "$IS_MAC" == "true" ]]; then
                # A login bash reads only the first of these that exists, so a new .bash_profile would hide a .profile
                for file in .profile .bash_login .bash_profile; do
                    [[ ! -f "$HOME/$file" ]] || login="$file"
                done
                echo "$HOME/$login"
            fi
            echo "$HOME/.bashrc"
            ;;
        fish) echo "${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/ikon.fish" ;;
    esac
    case "$IS_MAC:$shell" in
        *:fish | true:zsh | true:bash) ;;
        *) echo "$HOME/.profile" ;;
    esac
}

# Finds an earlier run's per-user installs, even from a terminal opened before that run, and puts them back on PATH if
# a shell profile lost them. A version that is too old is left off PATH, because it would be found before a newer copy
# installed for every user.
use_user_installs() {
    local version
    version="$(dotnet_version "$DOTNET_USER_ROOT/dotnet")"
    if [[ "${version%%.*}" -ge "$DOTNET_SDK_MAJOR" ]] 2> /dev/null; then
        add_variable DOTNET_ROOT "$DOTNET_USER_ROOT"
        add_path "$DOTNET_USER_ROOT"
    fi

    version="$("$NODE_USER_ROOT/node/bin/node" --version 2> /dev/null)"
    version="${version#v}"
    if [[ "${version%%.*}" -ge "$NODE_MAJOR" ]] 2> /dev/null; then
        add_path "$NODE_USER_ROOT/node/bin"
    fi

    if [[ -x "$DOTNET_TOOLS_DIR/ikon" ]]; then
        add_path "$DOTNET_TOOLS_DIR"
    else
        # Only for this run. Without it, `dotnet tool install` tells the person to add the folder to PATH
        export PATH="$DOTNET_TOOLS_DIR:$PATH"
    fi
}

# Puts a folder first on PATH, now and in every new shell
add_path() {
    [[ "$PATH" == "$1:"* ]] || export PATH="$1:$PATH"
    if [[ "$PERSIST" == "true" && $'\n'"$ADDED_PATHS" != *$'\n'"$1"$'\n'* ]]; then
        ADDED_PATHS="$ADDED_PATHS$1"$'\n'
    fi
    persist "export PATH=\"${1/#$HOME/\$HOME}:\$PATH\"" "fish_add_path --global --prepend ${1/#$HOME/\$HOME}"
}

# Sets a variable now and in every new shell
add_variable() {
    export "$1=$2"
    persist "export $1=\"${2/#$HOME/\$HOME}\"" "set -gx $1 ${2/#$HOME/\$HOME}"
}

# Adds a line, $1, to the files the person's shell reads at start, or $2 when the shell is fish
persist() {
    local profile line
    [[ "$PERSIST" == "true" ]] || return 0
    while IFS= read -r profile; do
        line="$1"
        [[ "$profile" != *.fish ]] || line="$2"
        mkdir -p "${profile%/*}"
        if ! grep -qxF "$line" "$profile" 2> /dev/null; then
            # If the file does not end in a line break, the new line would become part of its last line
            { [[ ! -s "$profile" || -z "$(tail -c 1 "$profile")" ]] || printf '\n' >> "$profile"; printf '%s\n' "$line" >> "$profile"; } 2> /dev/null ||
                say "Could not write to $profile. Add this line to it: $line" "$ATTENTION"
        fi
    done < <(shell_profiles)
}

# --- .NET SDK ----------------------------------------------------------------------------------------

install_dotnet() {
    if [[ "$MACHINE" == "true" && "$IS_MAC" == "true" ]]; then
        install_mac_pkg "https://builds.dotnet.microsoft.com/dotnet/Sdk/$DOTNET_SDK_VERSION/dotnet-sdk-$DOTNET_SDK_VERSION-osx-$(cpu_arch).pkg" "$MICROSOFT_TEAM" || return 1
        export PATH="/usr/local/share/dotnet:$PATH"
        return 0
    fi

    if [[ "$MACHINE" == "true" ]]; then
        # A distribution's package can be older than the SDK needed, so its version is checked
        local installed
        if package_install "dotnet-sdk-$DOTNET_SDK_MAJOR.0" && hash -r && installed="$(tool_version dotnet)" && [[ "${installed%%.*}" -ge "$DOTNET_SDK_MAJOR" ]] 2> /dev/null; then
            return 0
        fi
        step dotnet "warning" "The package manager has no .NET SDK $DOTNET_SDK_MAJOR, so the installer puts it into $DOTNET_USER_ROOT"
    fi

    install_dotnet_for_user
}

# Microsoft's own install script, into the home folder. With "update" it leaves the dotnet program itself as it is, because
# a running program may use it, and adds the new version beside the old
install_dotnet_for_user() {
    local script="$TEMP_DIR/dotnet-install.sh"
    local options=(--channel "$DOTNET_SDK_MAJOR.0" --install-dir "$DOTNET_USER_ROOT" --no-path)
    if [[ "${1:-}" == "update" ]]; then
        options+=(--skip-non-versioned-files)
    fi
    remove_broken_dotnet
    download https://dot.net/v1/dotnet-install.sh -o "$script" || return 1
    quietly env TMPDIR="$TEMP_DIR" bash "$script" "${options[@]}" || return 1

    add_variable DOTNET_ROOT "$DOTNET_USER_ROOT"
    add_path "$DOTNET_USER_ROOT"
    install_icu
}

# Microsoft's script leaves every version folder that exists as it is, so a half-written one from an interrupted run
# would never be repaired. This removes an SDK that .NET does not list and, when .NET does not run at all, the newest
# version folders. After a full disk the dotnet file is empty, and then it runs and prints nothing
remove_broken_dotnet() {
    local output kind newest folder
    [[ -x "$DOTNET_USER_ROOT/dotnet" ]] || return 0
    output="$("$DOTNET_USER_ROOT/dotnet" --list-sdks 2> /dev/null)"
    for folder in "$DOTNET_USER_ROOT/sdk/$DOTNET_SDK_MAJOR".*; do
        [[ -z "$output" || ! -d "$folder" || $'\n'"$output" == *$'\n'"${folder##*/} "* ]] || rm -rf "$folder"
    done
    # Run outside the home folder, where a global.json that asks for another SDK would make .NET look broken
    output="$(cd / && "$DOTNET_USER_ROOT/dotnet" --version 2>&1)" && [[ -n "$output" ]] && return 0
    [[ "$output" != *ICU* ]] || return 0
    for kind in "$DOTNET_USER_ROOT"/{sdk,host/fxr,templates,sdk-manifests} "$DOTNET_USER_ROOT"/{shared,packs}/*; do
        newest="$(ls "$kind" 2> /dev/null | grep "^$DOTNET_SDK_MAJOR\." | sort -V | tail -n 1)"
        [[ -z "$newest" ]] || rm -rf "${kind:?}/$newest"
    done
}

# .NET needs the system's ICU library, which a minimal Linux (a container, a server) may lack
install_icu() {
    [[ "$IS_MAC" == "true" ]] && return 0
    [[ "$(version_error dotnet)" == *ICU* ]] || return 0

    # Debian and openSUSE put a version in the library's package name
    local package=libicu
    case "$PACKAGE_MANAGER" in
        apt)
            quietly as_root apt-get update
            package="$(apt-cache pkgnames libicu | grep -E '^libicu[0-9]+$' | sort -V | tail -n 1)"
            ;;
        pacman) package=icu ;;
        zypper) package="$(zypper -q search 'libicu*' | grep -Eo '\blibicu[0-9]+\b' | sort -V | tail -n 1)" ;;
    esac

    if [[ -z "$package" ]] || ! package_install "$package"; then
        problem ".NET needs the ICU library, which is not installed. Install it with $(package_command "${package:-libicu-dev}")"
        return 1
    fi
}

# --- Node.js -----------------------------------------------------------------------------------------

install_node() {
    # When a version manager installed the Node.js here, it also installs the new one
    local manager
    manager="$(node_version_manager)"
    if [[ -n "$manager" ]]; then
        install_node_with "$manager" || return 1
        install_libatomic
        return
    fi

    if [[ "$MACHINE" == "true" && "$IS_MAC" == "true" ]]; then
        install_mac_pkg "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION.pkg" "$NODE_TEAM" || return 1
        export PATH="/usr/local/bin:$PATH"
        return 0
    fi

    if [[ "$MACHINE" == "true" ]]; then
        case "$PACKAGE_MANAGER" in
            apt|dnf)
                local repo=deb setup="$TEMP_DIR/nodesource-setup.sh"
                [[ "$PACKAGE_MANAGER" == "dnf" ]] && repo=rpm
                download "https://$repo.nodesource.com/setup_$NODE_MAJOR.x" -o "$setup" &&
                    quietly as_root bash "$setup" && package_install nodejs && hash -r && return 0
                ;;
            pacman) package_install nodejs npm && hash -r && return 0 ;;
        esac
        step node "warning" "The package manager has no Node.js $NODE_MAJOR, so the installer puts it into $NODE_USER_ROOT"
    fi

    install_node_for_user
}

# The official archive, checked against its published digest, into the home folder
install_node_for_user() {
    local platform=linux name archive expected actual previous
    [[ "$IS_MAC" == "true" ]] && platform=darwin
    name="node-v$NODE_VERSION-$platform-$(cpu_arch)"
    archive="$TEMP_DIR/$name.tar.gz"

    download "https://nodejs.org/dist/v$NODE_VERSION/$name.tar.gz" -o "$archive" || return 1
    expected="$(download "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" | awk -v file="$name.tar.gz" '$2 == file { print $1 }')"
    if [[ -z "$expected" ]]; then
        problem "The published checksum of Node.js could not be downloaded"
        return 1
    fi
    # macOS has only shasum, and some Linux systems only sha256sum
    actual="$({ sha256sum "$archive" || shasum -a 256 "$archive"; } 2> /dev/null | awk '{ print $1 }')"
    if [[ "$expected" != "$actual" ]]; then
        problem "The Node.js download does not match its published checksum"
        return 1
    fi

    # Every version has a folder of its own. The link named node points to the newest, so PATH stays right
    mkdir -p "$NODE_USER_ROOT"
    rm -rf "${NODE_USER_ROOT:?}/$name"
    tar -xzf "$archive" -C "$NODE_USER_ROOT" || return 1
    previous="$(cd "$NODE_USER_ROOT/node" 2> /dev/null && pwd -P)"
    [[ -z "$previous" ]] || keep_global_packages "$previous" "$NODE_USER_ROOT/$name"
    ln -sfn "$NODE_USER_ROOT/$name" "$NODE_USER_ROOT/node"
    add_path "$NODE_USER_ROOT/node/bin"
    install_libatomic
}

# npm keeps its global packages, such as a coding agent, in the Node.js folder. This copies the ones the new folder, $2,
# lacks from the old one, $1
keep_global_packages() {
    local from="$1/lib/node_modules" item
    [[ "$1" != "$2" ]] || return 0
    for item in "$from"/* "$from"/@*/* "$1"/bin/*; do
        # A scope such as @anthropic-ai is a folder of packages, which the second pattern copies one by one
        [[ -e "$item" && "${item##*/}" != @* ]] || continue
        local target="$2${item#"$1"}"
        [[ -e "$target" || -L "$target" ]] && continue
        mkdir -p "${target%/*}"
        cp -Rp "$item" "$target" || problem "Some global npm packages were not copied from $1"
    done
}

# Node.js's own Linux build links libatomic, which a minimal Linux (a container, a server) may lack
install_libatomic() {
    [[ "$IS_MAC" == "true" ]] && return 0
    [[ "$(version_error node)" == *libatomic* ]] || return 0

    local package=libatomic1
    case "$PACKAGE_MANAGER" in dnf) package=libatomic ;; pacman) package=gcc-libs ;; esac

    if ! package_install "$package"; then
        problem "Node.js needs the libatomic library, which is not installed. Install it with $(package_command "$package")"
        return 1
    fi
}

# nvm, fnm or volta when the active node is theirs, or when there is no node and one is installed
node_version_manager() {
    local real
    if command -v node > /dev/null 2>&1; then
        real="$(cd "$(dirname "$(command -v node)")" && pwd -P)"
        case "$real" in
            */.nvm/versions/node/*) echo nvm ;;
            */fnm/node-versions/*|*/fnm_multishells/*) echo fnm ;;
            */.volta/*) echo volta ;;
        esac
    elif [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]]; then
        echo nvm
    elif command -v fnm > /dev/null 2>&1; then
        echo fnm
    elif command -v volta > /dev/null 2>&1; then
        echo volta
    fi
}

install_node_with() {
    local bin=""
    case "$1" in
        nvm)
            # nvm is not written for `set -u`
            export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
            set +u
            # shellcheck disable=SC1091
            . "$NVM_DIR/nvm.sh" && run nvm install "$NODE_MAJOR" && run nvm alias default "$NODE_MAJOR" && bin="$(dirname "$(nvm which default)")"
            set -u
            [[ -n "$bin" ]] || return 1
            ;;
        fnm)
            run fnm install "$NODE_MAJOR" && run fnm default "$NODE_MAJOR" || return 1
            bin="${FNM_DIR:-$HOME/.local/share/fnm}/aliases/default/bin"
            ;;
        volta)
            run volta install "node@$NODE_MAJOR" || return 1
            bin="${VOLTA_HOME:-$HOME/.volta}/bin"
            ;;
    esac
    # On PATH for this run only: the version manager's own shell setup keeps it there from now on
    export PATH="$bin:$PATH"
    ADDED_PATHS="$ADDED_PATHS$bin"$'\n'
}

# --- Git -----------------------------------------------------------------------------------------------

install_git() {
    if [[ "$IS_MAC" == "true" ]]; then
        if xcode-select -p > /dev/null 2>&1; then
            # The tools are there but git does not run, for example because Xcode's license was not accepted
            problem "$(version_error git)"
            return 1
        fi
        # Only Apple's own dialog installs the command line tools that bring git
        xcode-select --install > /dev/null 2>&1 || true
        if [[ "$INTERACTIVE" != "true" ]]; then
            problem "Finish installing Apple's command line tools in the dialog that opened, then run the installer again"
            return 1
        fi
        say "Click Install in the dialog that opened. Waiting for the install to finish" "$ATTENTION"
        local waited=0
        until xcode-select -p > /dev/null 2>&1 && git --version > /dev/null 2>&1; do
            [[ $waited -ge 1200 ]] && return 1
            sleep 5
            waited=$((waited + 5))
        done
        return 0
    fi

    if ! package_install git; then
        problem "The package manager did not install Git. Install it with $(package_command git)"
        return 1
    fi
    hash -r
}

# Installs a package from a URL, $1, after checking that the Apple developer team $2 signed it
install_mac_pkg() {
    # installer only takes a file with this ending
    local package="$TEMP_DIR/installer.pkg" signature
    download "$1" -o "$package" || return 1
    signature="$(pkgutil --check-signature "$package" 2>&1)"
    if [[ $? -ne 0 || "$signature" != *"Developer ID Installer: "*"($2)"* ]]; then
        problem "The download ${1##*/} is not signed by its publisher"
        return 1
    fi
    quietly as_root installer -pkg "$package" -target /
}

# --- The IKON tool -------------------------------------------------------------------------------------

install_ikon_tool() {
    # Uses a config file of its own, because a global tool install also reads NuGet settings from the current folder
    local config="$TEMP_DIR/NuGet.Config"
    cat > "$config" << 'EOF'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
</configuration>
EOF
    local common=(ikon --global --no-http-cache --configfile "$config")
    if [[ -n "$TOOL_VERSION" ]]; then
        common+=(--version "$TOOL_VERSION" --allow-downgrade)
    fi

    # Update what is there, install what is not, and replace an install too broken for either, or one whose command
    # is gone. A dev channel build (ikon-dev) also provides the 'ikon' command, so it is removed too, because this
    # installs the released tool. A command that no installed tool owns would keep the new one from being written
    logged dotnet tool update "${common[@]}" || logged dotnet tool install "${common[@]}"
    if [[ $? -ne 0 || ! -x "$DOTNET_TOOLS_DIR/ikon" ]]; then
        logged dotnet tool uninstall ikon --global; logged dotnet tool uninstall ikon-dev --global; rm -f "$DOTNET_TOOLS_DIR/ikon"
        logged dotnet tool install "${common[@]}" || { show_log; fail "The IKON tool could not be installed"; }
    fi

    add_path "$DOTNET_TOOLS_DIR"
    install_launcher
    add_path "$IKON_BIN_DIR"
    [[ -n "$(tool_version ikon)" ]] || fail "The IKON tool was installed but does not run"
    # With Git here already, this only lets plain git reach an app's ikon:// origin
    [[ "$(status_of git)" != "ok" ]] || run ikon --disable-auto-update install git ||
        step ikon "warning" "Git commands cannot reach an app's ikon:// origin. Run 'ikon install git' to try again"
}

# The tool's executable finds a .NET in the home folder only through DOTNET_ROOT, never through PATH,
# and a program started outside a terminal (Claude Desktop, an editor) takes PATH from the shell
# profile but not DOTNET_ROOT. This 'ikon', first on PATH, sets DOTNET_ROOT and starts the real
# 'ikon', which 'dotnet tool update' keeps replacing as before. A .NET installed for every user needs
# no launcher. Same text as in UserEnvironment.cs
install_launcher() {
    hash -r
    [[ "$(command -v dotnet)" == "$DOTNET_USER_ROOT/dotnet" ]] || return 0
    local launcher="$IKON_BIN_DIR/ikon"
    if ! { mkdir -p "$IKON_BIN_DIR" && cat > "$launcher.new" && chmod 755 "$launcher.new" && mv -f "$launcher.new" "$launcher"; }; then
        rm -f "$launcher.new"
        step ikon "warning" "Could not write $launcher, so programs started outside a terminal cannot run the IKON tool"
    fi << 'EOF'
#!/bin/sh
# Written by the IKON installer. A program started outside a terminal has PATH but not DOTNET_ROOT,
# which the IKON tool needs to find the .NET in the home folder.
if [ -z "${DOTNET_ROOT:-}" ] && [ -x "$HOME/.dotnet/dotnet" ]; then
    DOTNET_ROOT="$HOME/.dotnet"
    export DOTNET_ROOT
fi
if [ ! -x "$HOME/.dotnet/tools/ikon" ]; then
    echo "The IKON tool is not installed. Install it with: curl -fsSL https://ikonai.com/install.sh | bash" >&2
    exit 127
fi
exec "$HOME/.dotnet/tools/ikon" "$@"
EOF
}

main "$@"
