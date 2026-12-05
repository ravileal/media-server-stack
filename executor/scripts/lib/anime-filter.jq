# anime-filter.jq — o filtro do retrato de progresso do anime, isolado para poder ser testado.
#
# Recebe a resposta do `torrent-get` do Transmission (stdin) e devolve so' os torrents do anime
# que estao EM ANDAMENTO, no formato que o sampler publica. Tres args:
#   --arg label <label>      label que o transmission-add escreve no torrent do anime
#   --arg dir   <dir>        diretorio de download do anime, DENTRO do container
#   --argjson hashes <array> hashes que a FILA do anime-tracker diz estarem em voo (minusculos)
#
# Cada criterio so' vale quando o seu arg esta preenchido: diretorio vazio (startswith de string
# vazia) casaria com a fila inteira, que e' exatamente o que o filtro evita.
#
# O terceiro criterio existe porque label e diretorio sao escritos no MOMENTO do add: um torrent
# que ja' estava no cliente antes do `transmission-add` (add manual, linha antiga, retry de um
# stack anterior) nao tem nem um nem outro e sumia do retrato mesmo estando baixando. O hash vem
# da fila do tracker, que e' a fonte da verdade de "isto e' um anime", e a UI ja' junta por ele.
#
# O diretorio casa ELE MESMO ou um caminho DENTRO dele ($dir + "/"): startswith puro trataria
# `/downloads/anime-alt` como filho de `/downloads/anime`, e um segundo diretorio que comece com
# o mesmo nome entraria no retrato do anime.
#
# Usado por scripts/anime-download-progress.sh (`jq -c --arg ... -f`) e coberto por
# tests/anime-filter.test.sh.
[ .arguments.torrents[]?
  | select(
      (($label != "") and ((.labels // []) | index($label) != null))
      or (($dir != "") and ((.downloadDir // "") as $d | ($d == $dir or ($d | startswith($dir + "/")))))
      or (((.hashString // "") | ascii_downcase) as $h | ($hashes | index($h)) != null)
    )
  # somente o que esta em andamento: falta de bytes E status 1..4
  # (1 check-wait, 2 checking, 3 download-wait, 4 downloading). Parado/parado-para-seed
  # com falta de bytes nao entra: senao um torrent abandonado publicaria a cada tick.
  | select((.leftUntilDone // 0) > 0)
  | (.status // 0) as $st
  | select([1,2,3,4] | index($st) != null)
  | {
      info_hash: (.hashString // "" | ascii_downcase),
      name: (.name // ""),
      percent: (((.percentDone // 0) * 1000 | round) / 10),
      rate_download: (.rateDownload // 0),
      rate_upload: (.rateUpload // 0),
      eta_seconds: (.eta // -1),
      status: (.status // 0),
      left_bytes: (.leftUntilDone // 0),
      total_bytes: (.totalSize // 0),
      downloaded_bytes: (.downloadedEver // 0),
      download_dir: (.downloadDir // ""),
      error: (.error // 0),
      error_string: (.errorString // "")
    }
]
