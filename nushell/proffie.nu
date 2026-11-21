# Build and flash Hazel's sabers.

use sabers.nu [core boards sabers]

const repo = path self ..

def saber-ids [] {
    $sabers | each {|s| {value: $s.id, description: $s.name} }
}

def resolve [id: string, span: record]: nothing -> record {
    let matches = $sabers | where id == $id
    if ($matches | is-empty) {
        error make {
            msg: $'Unknown saber: ($id)'
            label: {
                text: 'run `proffie config list` for the list'
                span: $span
            }
        }
    }
    $matches | first
}

def out-dir [id: string]: nothing -> path {
    $repo | path join build $id
}

# Flags override the board's default menu options.
def fqbn [board: string, overrides: record]: nothing -> string {
    let spec = $boards | get $board
    let options = (
        $spec.options
        | merge ($overrides | compact)
        | items {|k, v| $'($k)=($v)' }
        | str join ','
    )
    $'($spec.fqbn):($options)'
}

# Uses nix when arduino-cli is not on PATH.
def --wrapped arduino [...args] {
    if (which arduino-cli | is-not-empty) {
        ^arduino-cli ...$args
    } else if (which nix | is-not-empty) {
        # nix shell empties TMPDIR, and the core's ctags then fails with
        # "cannot open temporary file".
        let tmp = $env.TMPDIR? | default '/tmp'
        (^nix shell nixpkgs#arduino-cli -c
            env $'TMPDIR=($tmp)' arduino-cli ...$args)
    } else {
        error make --unspanned {
            msg: 'arduino-cli not found'
            help: 'Install arduino-cli (https://arduino.github.io/arduino-cli/) or nix.'
        }
    }
}

def require-core []: nothing -> nothing {
    let installed = (arduino core list --json
        | from json
        | get platforms
        | where id == $core.id)
    if ($installed | is-empty) {
        error make --unspanned {
            msg: $'Board package ($core.id) is not installed'
            help: 'Run `proffie board install` first.'
        }
    }
}

# Install the Proffieboard board package.
#
# Run once per machine before `proffie firmware build`. Reinstalling the same
# version does nothing.
export def "board install" [
    --version: string  # Board package version; defaults to the verified one
]: nothing -> nothing {
    let version = $version | default $core.version
    arduino core update-index --additional-urls $core.url
    (arduino core install $'($core.id)@($version)'
        --additional-urls $core.url)
}

# List the proffie commands.
export def main []: nothing -> table {
    help commands
    | where name starts-with 'proffie '
    | select name description
}

# List the sabers.
export def "config list" []: nothing -> table {
    $sabers
}

# Show one saber: its registry row, default FQBN and build folder.
export def "config show" [
    id: string@saber-ids  # The saber to show
]: nothing -> record {
    let saber = resolve $id (metadata $id).span
    $saber | merge {
        fqbn: (fqbn $saber.board {})
        out_dir: (out-dir $saber.id)
    }
}

# Compile a saber's firmware into build/<id>/.
export def "firmware build" [
    id: string@saber-ids  # The saber to build
    --usb: string  # Board menu `usb`; defaults per board
    --dosfs: string  # Board menu `dosfs`; defaults per board
    --opt: string  # Board menu `opt`; defaults per board
]: nothing -> nothing {
    let saber = resolve $id (metadata $id).span
    require-core
    let out = out-dir $saber.id

    # arduino-cli splits the compile recipe with shell quoting. The single
    # quotes keep the double quotes, so CONFIG_FILE stays a string literal.
    # build.extra_flags is not free: the board uses it for its own flags.
    let define = $"compiler.cpp.extra_flags='-DCONFIG_FILE=\"($saber.config)\"'"

    (arduino compile
        --fqbn (fqbn $saber.board {usb: $usb, dosfs: $dosfs, opt: $opt})
        --build-property $define
        --build-path ($out | path join work)
        --output-dir $out
        $repo)
}

# Compile a saber and flash it over USB.
export def "firmware flash" [
    id: string@saber-ids  # The saber to flash
    --port (-p): string  # Serial port; see `proffie board ports`
    --usb: string  # Board menu `usb`; defaults per board
    --dosfs: string  # Board menu `dosfs`; defaults per board
    --opt: string  # Board menu `opt`; defaults per board
]: nothing -> nothing {
    let saber = resolve $id (metadata $id).span
    let port = $port | default { detect-port }
    firmware build $id --usb $usb --dosfs $dosfs --opt $opt

    (arduino upload
        --fqbn (fqbn $saber.board {usb: $usb, dosfs: $dosfs, opt: $opt})
        --input-dir (out-dir $saber.id)
        --port $port
        $repo)
}

# The address of each serial port that matches a Proffieboard.
def proffie-ports []: record -> list<string> {
    $in
    | get -o detected_ports
    | default []
    | where {|p|
        $p.matching_boards?
        | default []
        | any {|b| $b.fqbn | str starts-with $'($core.id):' }
    }
    | get port.address
}

# Without a port, the 1200 bps touch that enters DFU does not run, and
# stm32l4-upload times out.
def detect-port []: nothing -> string {
    let found = arduino board list --json | from json | proffie-ports
    match ($found | length) {
        1 => ($found | first)
        0 => {
            error make --unspanned {
                msg: 'No Proffieboard found'
                help: 'Connect the board, or pass --port. See `proffie board ports`.'
            }
        }
        _ => {
            error make --unspanned {
                msg: $'More than one Proffieboard found: ($found | str join ", ")'
                help: 'Pass --port to choose one.'
            }
        }
    }
}

# List connected boards.
export def "board ports" []: nothing -> any {
    arduino board list
}

def --wrapped repo-git [...args] {
    ^git -C $repo ...$args
}

# Fast-forward master to upstream, push it to the fork, and list releases.
#
# Fetches upstream's branches and tags. Fast-forwards local master to
# upstream/master and refuses anything else. Pushes master and tags to
# origin. hazels-sabers is untouched: it moves by rebase onto a release
# tag. Lists release tags newer than its base. `behind` counts the commits
# the fork's master lacked before the sync. The push sends them, unless
# --no-push.
export def "upstream sync" [
    --no-push  # Update local refs only
]: nothing -> record {
    repo-git fetch upstream --tags --prune
    let before = repo-git rev-parse --short master | str trim
    let current = repo-git rev-parse --abbrev-ref HEAD | str trim
    # A refspec cannot update the checked-out branch.
    if $current == 'master' {
        repo-git merge --ff-only upstream/master
    } else {
        repo-git fetch . upstream/master:master
    }
    let after = repo-git rev-parse --short master | str trim
    repo-git fetch --quiet origin master
    let ahead = repo-git rev-list --count origin/master..master | str trim | into int
    if not $no_push {
        repo-git push origin master --tags
    }

    let base = (
        repo-git describe --tags --abbrev=0 --match 'v*'
            (repo-git merge-base hazels-sabers upstream/master | str trim)
        | str trim
    )
    {
        master: (if $before == $after { $after } else { $'($before)..($after)' })
        behind: $ahead
        base: $base
        newer_releases: (
            repo-git tag --list 'v*' --sort=-v:refname --contains $base
            | lines
            | where $it != $base
        )
    }
}

const library = path self '../../Sound Fonts/Library'

# The font folders and tracks that a saber's presets name.
def preset-assets [config: path]: nothing -> record {
    # A commented-out preset is not on the card.
    let entries = (
        open --raw $config
        | str replace --all --regex '(?s)/\*.*?\*/' ''
        | str replace --all --regex '//[^\n]*' ''
        | parse --regex '\{\s*"(?<fonts>[^"]*)"\s*,\s*"(?<track>[^"]*)"'
    )
    {
        fonts: (
            $entries.fonts
            | each { split row ';' }
            | flatten
            | where $it != ''
            | uniq
        )
        tracks: ($entries.track | where $it != '' | uniq)
    }
}

# One key, no Enter needed.
def confirm-prompt [
    message: string
    --default-yes  # Enter answers yes
]: nothing -> bool {
    let hint = if $default_yes { '(Y/n)' } else { '(y/N)' }
    print --no-newline $'($message) ($hint) > '
    let key = (input listen --types [key]).code? | default '' | str lowercase
    print $key  # `input listen` does not echo
    if $default_yes { $key in [enter y] } else { $key == 'y' }
}

def rsync-changes [name: string, args: list<string>]: nothing -> record {
    let result = ^rsync ...$args | complete
    if $result.exit_code != 0 {
        error make --unspanned {
            msg: $'rsync failed for ($name)'
            help: ($result.stderr | str trim)
        }
    }
    let lines = $result.stdout | lines
    {
        # --itemize-changes prints an 11-character code, a space, the path.
        copied: (
            $lines
            | where ($it | str starts-with '>f')
            | each { str substring 12.. }
        )
        deleted: (
            $lines
            | where ($it | str starts-with '*deleting')
            | each { str replace --regex '^\*deleting\s+' '' }
        )
    }
}

def print-changes [name: string, changes: record]: nothing -> nothing {
    print ''
    print $'(ansi light_blue)($name)(ansi reset)'
    for file in $changes.copied {
        print $'  (ansi green)+ ($file)(ansi reset)'
    }
    for file in $changes.deleted {
        print $'  (ansi red)- ($file)(ansi reset)'
    }
}

# Copy the fonts and tracks a saber's presets name to its SD card.
#
# Sources are in `Sound Fonts/Library`, beside the repo. Each synced font
# folder becomes an exact copy: files the library lacks are deleted from
# it. Everything else on the card stays. Lists what the library lacks.
#
# Asks before each font or track that changes. Enter syncs it, unless the
# sync deletes files. At the end, offers to eject the card.
export def "fonts sync" [
    id: string@saber-ids  # The saber whose presets to read
    card: path  # The mounted SD card, e.g. /Volumes/SABER
    --dry-run (-n)  # Show what would be copied and deleted
    --yes (-y)  # Sync every change without asking
]: nothing -> nothing {
    let saber = resolve $id (metadata $id).span
    if not ($card | path exists) {
        error make {
            msg: $'No such directory: ($card)'
            label: {text: 'mount the SD card first', span: (metadata $card).span}
        }
    }
    let assets = preset-assets ($repo | path join $saber.config)
    let items = (
        ($assets.fonts | each {|f| {kind: font, name: $f, dir: true} })
        ++ ($assets.tracks | each {|t| {kind: track, name: $t, dir: false} })
    )
    # --delete must never reach above the folder a preset names.
    let unsafe = $items | where {|i|
        ($i.name | str starts-with '/') or ('..' in ($i.name | path split))
    }
    if ($unsafe | is-not-empty) {
        error make --unspanned {
            msg: $'Unsafe preset paths: ($unsafe.name | str join ", ")'
        }
    }
    # rsync cannot copy a font folder onto a file of the same name, and
    # would stop partway through the sync.
    let blocked = $items | where {|i|
        let dest = $card | path join $i.name
        $i.dir and ($dest | path exists) and (($dest | path type) != dir)
    }
    if ($blocked | is-not-empty) {
        error make --unspanned {
            msg: $'Files on the card block font folders: ($blocked.name | str join ", ")'
            help: 'Delete or rename these files on the card, then sync again.'
        }
    }
    # FAT keeps mtimes to 2 s, and stores no owner or mode.
    let rsync_args = [
        --recursive
        --times
        --modify-window=1
        --exclude=.DS_Store
        # macOS writes ._* files to hold extended attributes on FAT.
        --exclude=._*
        --itemize-changes
        --mkpath
    ]

    let results = $items | each {|item|
        let src = $library | path join $item.name
        let dest = $card | path join $item.name
        if not ($src | path exists) {
            return {
                kind: $item.kind
                name: $item.name
                status: (if ($dest | path exists) { 'card only' } else { 'missing' })
                copied: 0
                deleted: 0
            }
        }
        let paths = if $item.dir {
            [--delete $'($src)/' $dest]
        } else {
            [$src $dest]
        }
        let plan = rsync-changes $item.name [...$rsync_args --dry-run ...$paths]
        let row = {
            kind: $item.kind
            name: $item.name
            status: 'unchanged'
            copied: ($plan.copied | length)
            deleted: ($plan.deleted | length)
        }
        if ($plan.copied | is-empty) and ($plan.deleted | is-empty) {
            return $row
        }
        if $dry_run {
            return ($row | update status 'would sync')
        }
        if not $yes {
            print-changes $item.name $plan
            let accepted = if ($plan.deleted | is-empty) {
                confirm-prompt --default-yes 'Sync?'
            } else {
                confirm-prompt 'Sync?'
            }
            if not $accepted {
                return ($row | update status 'skipped')
            }
        }
        let done = rsync-changes $item.name [...$rsync_args ...$paths]
        $row
        | update status 'synced'
        | update copied ($done.copied | length)
        | update deleted ($done.deleted | length)
    }

    print ''
    print ($results | table)
    # Gets the copies onto the card even if the user keeps it mounted.
    if not $dry_run { ^sync }
    let ejectable = (
        not $dry_run
        and ($card | path expand | str starts-with '/Volumes/')
        and (is-terminal --stdin)
    )
    if $ejectable and (confirm-prompt $'Eject ($card)?') {
        ^diskutil eject $card
    }
}
