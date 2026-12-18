# AGENTS.md — media-stack

Antes de mudar comportamento de provisionamento ou download, ler o domínio correspondente em `~/projects/specs/media-stack/`, começando pelo `index.md` do projeto. Domínios escritos hoje: `provision` e `download`.

- A spec é a fonte do comportamento esperado; divergência entre spec e código se sinaliza ao operador em vez de decidir em silêncio.
- Ao propor qualquer ajuste de spec, usar a skill `writing-specs`.

## Deploy

Deploy/publicação deste ecossistema vai pela pipeline do hub; o ban central e exceções ficam em `/home/ravi/AGENTS.md` (`## Deploy e publicação (ban global)`). Comandos `setup.sh`/`docker compose` nos docs são dev/debug, não o caminho de deploy de produção.
