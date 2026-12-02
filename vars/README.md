# vars

Where clan vars land: `per-machine/<host>/<generator>/<file>/` and
`shared/<generator>/<file>/`, each holding either a public `value` or an
age-encrypted `secret` written by `clan vars generate` and never by hand. The
readers of a `secret` are the machine it belongs to and the users registered
under [`sops/`](../sops/README.md); the `secret-shapes` check refuses a
`secret` file that is not sops ciphertext.

[Secrets](../docs/secrets.md) owns which generators exist and how to declare
one; a new generator is a reviewed change rather than a side effect.
