# Proveniência da cópia vendored — @nerv/test-sdk 0.1.0

Cópia fiel (sem edição manual) da dist do piloto do SDK de testes do
nervature, vendored inteira para `scripts/lib/nerv-test-sdk/` conforme o
canal decidido pelo manager: dist versionada no repo nervature, zero
registry, zero dependências de runtime (Node >=18, ESM).

- Origem: repo nervature, branch `feat/test-sdk-pilot`
- Commit: `26d6e441504055736076fe922a66b3dbd13df6a1` (2026-12-15T03:05:06-03:00, "docs(sdk): drop domain terms from source header")
- Conteúdo copiado: `sdk/test/dist/*` (byte-idêntico, conferido com `diff -r`)
  mais `sdk/test/package.json` (nome `@nerv/test-sdk`, versão `0.1.0`,
  private, entrypoint `dist/index.js` + tipos `dist/index.d.ts`)
- Regeneração (nunca editar esta cópia à mão): no checkout do nervature no
  commit acima, reconstruir com `cd sdk/test && npm run build`
  (`tsc -p tsconfig.json`) ou restaurar a dist versionada com
  `git checkout 26d6e44 -- sdk/test/dist sdk/test/package.json`, e recopiar
  `dist/` + `package.json` para cá conferindo com `diff -r`.
- Consumo: import por caminho relativo estável a partir do driver
  (`./lib/nerv-test-sdk/dist/index.js`); o token vai só por arquivo/header
  do hub, nunca em URL ou log.
