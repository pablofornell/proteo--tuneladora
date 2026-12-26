# Machine records

A private git repository of its own, inside the Tuneladora workflow repo, which ignores it.
It holds real addresses, services and history: **never push it to a public place.**

```bash
git -C machines status              # from the workflow repo root
git -C machines add -A && git -C machines commit
```

Commits stay on this computer until you add a remote. Pushing is refused for every remote
you have not approved:

```bash
git -C machines remote add origin <private-url>
git -C machines config --add tuneladora.privateRemote <private-url>
```
