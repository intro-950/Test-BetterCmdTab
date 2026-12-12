remove_swipe_preset() {
    local domain=$1 mode
    mode=$(/usr/bin/defaults read "$domain" Switcher.swipeMode 2>/dev/null) || return 0
    if [[ "$mode" == openSwitcherDown ]]; then
        /usr/bin/defaults write "$domain" Switcher.experimentalSwipeTrigger -bool false
        /usr/bin/defaults delete "$domain" Switcher.swipeMode
    fi
}

apply_presets() {
    /usr/bin/osascript -l JavaScript - "$1" <<'JAVASCRIPT'
ObjC.import('Foundation');

function run(argv) {
    const prefs = $.NSUserDefaults.alloc.initWithSuiteName(argv[0]);
    const appRulesKey = 'Switcher.appExceptions';
    const finder = 'com.apple.finder';
    const existing = ObjC.deepUnwrap(prefs.arrayForKey(appRulesKey));
    const legacy = ObjC.deepUnwrap(prefs.arrayForKey('Switcher.excludedBundleIDs'));
    const rules = Array.isArray(existing) ? existing : (legacy || []).map(function (id) {
        return {bundleID: id, hide: 'always', ignore: 'never'};
    });
    let hasFinder = false;
    for (const rule of rules) {
        if (rule && rule.bundleID === finder) {
            rule.hide = 'always';
            hasFinder = true;
        }
    }
    if (!hasFinder) rules.push({bundleID: finder, hide: 'always', ignore: 'never'});

    prefs.setObjectForKey(ObjC.wrap(rules), appRulesKey);
    prefs.setBoolForKey(true, 'Switcher.experimentalSwipeTrigger');
    prefs.setObjectForKey($('openSwitcherDown'), 'Switcher.swipeMode');
    prefs.setIntegerForKey(4, 'Switcher.swipeFingerCount');
    prefs.setBoolForKey(false, 'Switcher.swipeCommitOnRelease');
    prefs.setBoolForKey(false, 'Switcher.letterHintsEnabled');
    prefs.setIntegerForKey(0, 'Switcher.revealDelayMs');
    // On first launch the app translates pre-#170 values from a 120% baseline.
    const scale = prefs.boolForKey('Switcher.panelScaleRebased') ? 75 : 90;
    prefs.setIntegerForKey(scale, 'Switcher.panelScalePercent');
    if (!prefs.synchronize) throw new Error('Не удалось записать настройки BetterCmdTab.');
}
JAVASCRIPT
}
