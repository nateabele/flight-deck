"""Acceptance checks for the limited native compatibility spike, not production fidelity."""


def validate_result(result):
    def require(condition, label):
        if not condition:
            raise ValueError('probe invariant failed: ' + label)

    for key in ('fingerprintRejected', 'revokedRejected', 'subframeRejected', 'terminationDelegate'):
        require(result[key] is True, key)
    require(result['terminatedPID'] > 0, 'owned process was terminated')
    require(result['visibleWindowsAfterOffscreen'] == 0, 'offscreen boot opened no visible window')
    require(result['handlerAfterNavigation'] is False, 'navigation has no native handler')
    for phase in ('isolationBeforeNavigation', 'isolationAfterNavigation'):
        for key in ('fileRead', 'networkRead', 'handler', 'token'):
            require(result[phase][key] is False, phase + '.' + key)
    require(result['duplicate'] == {'duplicate': True, 'sequence': 1}, 'original duplicate acknowledgment')
    for phase, count in (('offscreen', 20), ('closed', 5), ('restart', 2)):
        value = result[phase]
        require(value['nodes'] == 1000, phase + ' node count')
        require(value['sequence'] == count, phase + ' sequence')
        require(len(value['samples']) == count, phase + ' sample count')
        require(value['state'] == {'value': 'dirty local', 'focused': True, 'start': 2, 'end': 5},
                phase + ' preserved interaction state')
