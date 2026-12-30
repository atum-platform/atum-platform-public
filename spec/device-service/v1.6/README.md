# Device service 1.6

Native SSH usernames preserve exact case and accept ASCII [A-Za-z_][A-Za-z0-9_-]{0,31}, matching migration 0519. No case folding or whitespace trimming is permitted. Request enrollment, enrollment response and controller native-list response share this rule. Versions 1.3, 1.4 and 1.5 and every inherited fixture remain immutable. This additive successor retains the legacy schema branch and adds the case-preserving branch. The inherited frame profile stays 1.2.

Release validators consuming 1.6 before enabling uppercase enrollment in the authority. Validate positive and negative username fixtures in Python, Node and the consuming TypeScript interpreter.
