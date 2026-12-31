#!/bin/sh
# Generates a randomized decoy index.html on each container start.
#
# Anti-fingerprinting: if every MoaV box served the SAME page, all installs
# would form one identifiable cohort. So we randomize on two axes per deploy:
#   1. the ARCHETYPE (which kind of site this looks like) -- backgammon game,
#      "coming soon" landing, personal notes page, ...; and
#   2. within the archetype, the title/heading/footer wording, a color theme,
#      and a random HTML comment so even two installs of the same archetype
#      differ in structure, copy, palette and body hash.
# Add a new archetype by dropping web/decoy-<name>.html.template and a matching
# case branch below -- more archetypes = smaller, less identifiable cohorts.

TEMPLATE_DIR="/template"
OUTPUT="/usr/share/nginx/html/index.html"

rand() { od -An -N2 -tu2 /dev/urandom | tr -d ' '; }

# --- pick an archetype template ----------------------------------------------
# index.html.template is the backgammon game (kept for backward compat); the
# decoy-*.html.template files are additional archetypes.
set -- "$TEMPLATE_DIR/index.html.template"
for extra in "$TEMPLATE_DIR"/decoy-*.html.template; do
    [ -f "$extra" ] && set -- "$@" "$extra"
done
# Drop any that don't exist (the first may be missing on odd layouts).
[ -f "$1" ] || shift 2>/dev/null
if [ "$#" -eq 0 ] || [ ! -f "$1" ]; then
    echo "40-randomize: no decoy template found, skipping"
    exit 0
fi
SEED=$(rand)
shift $(( SEED % $# ))
TEMPLATE="$1"
ARCHE=$(basename "$TEMPLATE" .html.template)

# --- archetype-specific wording pools ----------------------------------------
case "$ARCHE" in
    decoy-construction)
        set -- "Coming Soon" "Under Construction" "We'll Be Right Back" \
               "Launching Soon" "Site Maintenance" "Almost There" "New Site Incoming"
        SEED=$(rand); shift $(( SEED % $# )); TITLE="$1"
        set -- "COMING SOON" "UNDER CONSTRUCTION" "WE'LL BE RIGHT BACK" \
               "LAUNCHING SOON" "ALMOST READY" "STAY TUNED"
        SEED=$(rand); shift $(( SEED % $# )); HEADING="$1"
        set -- "Our new site is on its way." "Something great is in the works." \
               "We're building something better." "Back online shortly." \
               "Thanks for stopping by early." "Big things are coming."
        SEED=$(rand); shift $(( SEED % $# )); FOOTER="$1"
        ;;
    decoy-notes)
        set -- "Notes" "Field Notes" "My Notebook" "Scratchpad" "Jottings" \
               "Margins" "Commonplace" "Daily Notes" "Loose Pages"
        SEED=$(rand); shift $(( SEED % $# )); TITLE="$1"
        set -- "Field Notes" "A Notebook" "Scratchpad" "Marginalia" \
               "Loose Pages" "Commonplace Book" "Odds & Ends"
        SEED=$(rand); shift $(( SEED % $# )); HEADING="$1"
        set -- "Notes, links and half-finished thoughts." "A quiet corner of the web." \
               "Written down so I don't forget." "Occasional notes." \
               "Things worth remembering." "Mostly for myself."
        SEED=$(rand); shift $(( SEED % $# )); FOOTER="$1"
        ;;
    *)
        # backgammon (index.html.template)
        set -- "Backgammon" "Backgammon Online" "Classic Backgammon" "Board Game" \
               "Nard Game" "Tavla" "Tawla Online" "Backgammon Board" \
               "Play Backgammon" "BG Game"
        SEED=$(rand); shift $(( SEED % $# )); TITLE="$1"
        set -- "BACKGAMMON" "CLASSIC BACKGAMMON" "BOARD GAME" "NARD" "TAVLA" \
               "PLAY BACKGAMMON" "BACKGAMMON ONLINE" "TABLE GAME"
        SEED=$(rand); shift $(( SEED % $# )); HEADING="$1"
        set -- "Click a piece to select, then click destination to move" \
               "Select a checker and click where to move it" \
               "Tap a piece, then tap the target point" \
               "Pick up a piece and place it on a valid point" \
               "Click to select, click again to move" \
               "Choose your piece, then choose your destination"
        SEED=$(rand); shift $(( SEED % $# )); FOOTER="$1"
        ;;
esac

# --- color theme (shared across archetypes) ----------------------------------
SEED=$(rand)
THEME=$(( SEED % 8 ))
case $THEME in
    0) BG_COLOR="#1a1a2e"; ACCENT="#c8a96e"; FRAME="#2d1810"; BORDER="#5a3a1a"
       FELT="#2e6b45"; TRI_D="#1a3d28"; TRI_L="#c8a96e" ;;
    1) BG_COLOR="#151928"; ACCENT="#d4a855"; FRAME="#1c1412"; BORDER="#4a3520"
       FELT="#1e4a6e"; TRI_D="#12304a"; TRI_L="#d4a855" ;;
    2) BG_COLOR="#1e1a1a"; ACCENT="#b8955a"; FRAME="#3a1c10"; BORDER="#6b3a1a"
       FELT="#2a5e3e"; TRI_D="#1a3828"; TRI_L="#b8955a" ;;
    3) BG_COLOR="#161e1a"; ACCENT="#cba260"; FRAME="#281a0e"; BORDER="#523818"
       FELT="#2a6840"; TRI_D="#18402a"; TRI_L="#cba260" ;;
    4) BG_COLOR="#1c1a20"; ACCENT="#d9b068"; FRAME="#2a1810"; BORDER="#5e3e1e"
       FELT="#326e48"; TRI_D="#1e4230"; TRI_L="#d9b068" ;;
    5) BG_COLOR="#181c22"; ACCENT="#c0a058"; FRAME="#221614"; BORDER="#4e3418"
       FELT="#286040"; TRI_D="#183a26"; TRI_L="#c0a058" ;;
    6) BG_COLOR="#1a1826"; ACCENT="#d0a860"; FRAME="#2c1a14"; BORDER="#583a1c"
       FELT="#2c6842"; TRI_D="#1c3e2c"; TRI_L="#d0a860" ;;
    7) BG_COLOR="#141a24"; ACCENT="#ccaa5e"; FRAME="#261810"; BORDER="#54381a"
       FELT="#2a6644"; TRI_D="#1a3c2a"; TRI_L="#ccaa5e" ;;
esac

# Random comment (changes file hash per deploy)
RAND_COMMENT=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')

# --- generate output ---------------------------------------------------------
sed \
    -e "s|%%TITLE%%|${TITLE}|g" \
    -e "s|%%HEADING%%|${HEADING}|g" \
    -e "s|%%FOOTER%%|${FOOTER}|g" \
    -e "s|%%BG_COLOR%%|${BG_COLOR}|g" \
    -e "s|%%ACCENT_COLOR%%|${ACCENT}|g" \
    -e "s|%%BOARD_FRAME%%|${FRAME}|g" \
    -e "s|%%BOARD_BORDER%%|${BORDER}|g" \
    -e "s|%%FELT_COLOR%%|${FELT}|g" \
    -e "s|%%TRI_DARK%%|${TRI_D}|g" \
    -e "s|%%TRI_LIGHT%%|${TRI_L}|g" \
    -e "s|%%RANDOM_COMMENT%%|${RAND_COMMENT}|g" \
    "$TEMPLATE" > "$OUTPUT"

echo "40-randomize: generated decoy site (archetype=$ARCHE, theme=$THEME, title='$TITLE')"
