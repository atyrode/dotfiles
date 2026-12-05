# vars

Where clan vars land: `per-machine/<host>/<generator>/<file>/` and
`shared/<generator>/<file>/`, each holding either a public `value` or an
age-encrypted `secret` managed by Clan, never edited by hand. A secret is
readable by the `admins` group and the machine that declares it (or all
machines that declare it, for a shared generator). The `secret-shapes`
check rejects a `secret` file that is not sops ciphertext.

[Secrets](../docs/secrets.md) owns which generators exist and how to declare
one; a new generator is a reviewed change rather than a side effect.
