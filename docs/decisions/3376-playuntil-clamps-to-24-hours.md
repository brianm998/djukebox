# 3376: /playuntil clamps a distant time to 24 hours

A finite time further than 24 hours ahead fills 24 hours of music rather than
failing, so a client's date picker never produces an error. Only non-finite times
get 400.
