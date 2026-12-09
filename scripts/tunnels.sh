#!/usr/bin/env bash
# Abre os painéis da Infinite no seu navegador por túneis SSH (só em localhost).
# Fica em primeiro plano: Ctrl+C fecha os túneis.
#   Infinite OS -> https://localhost:1618
#   Infinite Ez -> https://localhost:3141
# Os certificados são autoassinados: o navegador vai mostrar um aviso, é esperado.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ssh -F "$ROOT/ssh_config" -o ExitOnForwardFailure=yes -N -L 127.0.0.1:1618:127.0.0.1:1618 infinite-os &
OS=$!
ssh -F "$ROOT/ssh_config" -o ExitOnForwardFailure=yes -N -L 127.0.0.1:3141:127.0.0.1:3141 infinite-ez &
EZ=$!
trap 'kill $OS $EZ 2>/dev/null' EXIT
echo "Infinite OS: https://localhost:1618"
echo "Infinite Ez: https://localhost:3141"
echo "Ctrl+C para fechar."
wait
