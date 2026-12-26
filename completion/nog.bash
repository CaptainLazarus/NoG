# Bash completion for NoG.
#
# Install this file as either
#   ~/.local/share/bash-completion/completions/nog
# or /usr/share/bash-completion/completions/nog.

_nog_commands='discover import export sync init add status projects commit log checkout config branch switch inherit rename move extract detach attach'

_nog_complete_paths() {
    local cur=$1
    compopt -o filenames 2>/dev/null || true
    mapfile -t COMPREPLY < <(compgen -f -- "$cur")
}

_nog_complete_dirs() {
    local cur=$1
    compopt -o dirnames 2>/dev/null || true
    mapfile -t COMPREPLY < <(compgen -d -- "$cur")
}

_nog_complete_words() {
    local cur=$1 words=$2
    COMPREPLY=( $(compgen -W "$words" -- "$cur") )
}

_nog_complete() {
    local cur=${COMP_WORDS[COMP_CWORD]}
    local command='' command_index=-1 i word previous

    # Find the command, skipping the optional project selector.  A path after
    # -p is an argument, not a command candidate.
    for ((i = 1; i < COMP_CWORD; i++)); do
        word=${COMP_WORDS[i]}
        if [[ $word == '-p' ]]; then
            ((i++))
            continue
        fi
        if [[ $word != -* ]]; then
            command=$word
            command_index=$i
            break
        fi
    done

    if (( command_index < 0 )); then
        if (( COMP_CWORD > 1 )) && [[ ${COMP_WORDS[COMP_CWORD-1]} == '-p' ]]; then
            _nog_complete_dirs "$cur"
        else
            _nog_complete_words "$cur" "-p --help -h --version $_nog_commands"
        fi
        return
    fi

    previous=${COMP_WORDS[COMP_CWORD-1]:-}
    if [[ $previous == '-p' || $previous == '--output' || $previous == '-o' || $previous == '--base' ]]; then
        _nog_complete_dirs "$cur"
        return
    fi

    case $command in
        discover)
            _nog_complete_dirs "$cur"
            ;;
        import|sync)
            if (( COMP_CWORD == command_index + 1 )); then
                _nog_complete_words "$cur" 'git'
            elif [[ ${COMP_WORDS[command_index+1]:-} != 'git' ]]; then
                _nog_complete_words "$cur" 'git'
            elif (( COMP_CWORD == command_index + 2 )); then
                _nog_complete_dirs "$cur"
            elif [[ $command == sync ]]; then
                _nog_complete_words "$cur" '--base --dry-run -n --output -o'
            else
                _nog_complete_words "$cur" '--recursive -r --dry-run -n --output -o'
            fi
            ;;
        export)
            if (( COMP_CWORD == command_index + 1 )); then
                _nog_complete_words "$cur" 'git'
            elif [[ ${COMP_WORDS[command_index+1]:-} != 'git' ]]; then
                _nog_complete_words "$cur" 'git'
            elif (( COMP_CWORD == command_index + 2 )); then
                _nog_complete_dirs "$cur"
            else
                _nog_complete_words "$cur" '--separate -s --depth -D --all -a --root -R --with-recovery --dry-run -n --output -o'
            fi
            ;;
        config)
            if (( COMP_CWORD == command_index + 1 )); then
                _nog_complete_words "$cur" 'list get set unset'
            elif (( COMP_CWORD == command_index + 2 )) && [[ $previous != list ]]; then
                _nog_complete_words "$cur" 'pins policy'
            elif [[ $previous == pins && ${COMP_WORDS[command_index+1]} == set ]]; then
                _nog_complete_words "$cur" 'auto preserve inherit'
            elif (( COMP_CWORD == command_index + 4 )) && [[ ${COMP_WORDS[command_index+2]} == policy ]]; then
                _nog_complete_dirs "$cur"
            else
                COMPREPLY=()
            fi
            ;;
        extract|detach|attach)
            if [[ $previous == --pins ]]; then
                _nog_complete_words "$cur" 'auto preserve inherit'
            elif [[ $cur == -* ]] || (( COMP_CWORD == command_index + 2 )); then
                _nog_complete_words "$cur" '--pins'
            else
                _nog_complete_dirs "$cur"
            fi
            ;;
        init|move)
            _nog_complete_dirs "$cur"
            ;;
        add)
            if [[ $cur == -* ]]; then
                _nog_complete_words "$cur" '--quiet -q --'
            else
                _nog_complete_paths "$cur"
            fi
            ;;
        status)
            _nog_complete_words "$cur" '--details -d --porcelain -P'
            ;;
        commit)
            if [[ $previous == '-m' ]]; then
                COMPREPLY=()
            else
                _nog_complete_words "$cur" '--all -a -m'
            fi
            ;;
        checkout)
            COMPREPLY=()
            ;;
        branch)
            COMPREPLY=()
            ;;
        switch)
            COMPREPLY=()
            ;;
        inherit|projects|log|rename)
            COMPREPLY=()
            ;;
        *)
            _nog_complete_words "$cur" "-p --help -h --version $_nog_commands"
            ;;
    esac
}

complete -F _nog_complete nog
