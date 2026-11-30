#!/usr/bin/env bash
# Funcoes e variaveis comuns. Rode os scripts no Git Bash (Windows) com o AWS CLI v2 configurado (~/.aws/credentials).
set -euo pipefail
export MSYS_NO_PATHCONV=1 AWS_PAGER="" AWS_DEFAULT_REGION=us-east-1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
STATE_DIR="$HERE/.state"
mkdir -p "$STATE_DIR"

REGION=us-east-1
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
PROJECT=creator-workbench
CLUSTER=creator-workbench
NS=creator-workbench
NODEGROUP=workers
LAUNCH_TEMPLATE=creator-workbench-nodes
ECR_REGISTRY="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
BUCKET="creator-workbench-materials-$ACCOUNT"
LOG_GROUP=/creator-workbench/containers
RDS_ID=creator-workbench-db
DB_SUBNET_GROUP=creator-workbench-db-subnet
# IDs fixos abaixo pertencem a ESTA conta/Learner Lab (VPC padrao 172.31.0.0/16); em outra conta, ajuste-os.
SG_APP=sg-08da4c9f8f5c0d45c     # legado (22 aberto ao mundo): NAO e usado pelo builder
SG_BUILDER_NAME=SG-CreatorWorkbench-Builder
SG_RDS_NAME=SG-CreatorWorkbench-RDS   # 3306 so de dentro da VPC; criado por ensure_rds_sg quando nao existe
VPC_ID="$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)"
SG_RDS="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_RDS_NAME" "Name=vpc-id,Values=$VPC_ID" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)"
[ "$SG_RDS" = "None" ] && SG_RDS=""
VPC_CIDR=172.31.0.0/16
EKS_VERSION=1.35
# subnets publicas em 3 AZs que o EKS aceita (us-east-1e nao aceita plano de controle)
EKS_SUBNETS="subnet-098b8a4940dcb9387,subnet-062df4ab57fc7706a,subnet-0082382002bca1861"
LAB_ROLE_ARN="arn:aws:iam::$ACCOUNT:role/LabRole"
KEY_NAME=vockey
KEY_FILE="$HOME/.ssh/labsuser.pem"
BUILDER_NAME=creator-workbench-builder
BACKEND_REF="${BACKEND_REF:-release/v3}"
FRONTEND_REPO="${FRONTEND_REPO:-https://github.com/HenriqueOrsoni/Creator-Workbench.git}"
FRONTEND_BRANCH="${FRONTEND_BRANCH:-release/v3}"
# arquivo com a chave da API do Claude (opcional). Nunca e impresso.
ANTHROPIC_ENV_FILE="${ANTHROPIC_ENV_FILE:-}"

log() { echo "[$(date +%H:%M:%S)] $*"; }

secret() { # secret NOME -> valor de .state/secrets.env
  grep -m1 "^$1=" "$STATE_DIR/secrets.env" | cut -d= -f2-
}

ensure_secrets() {
  if [ ! -f "$STATE_DIR/secrets.env" ]; then
    echo "Falta $STATE_DIR/secrets.env (DB_PASSWORD, JWT_SECRET, MAIL_USERNAME, MAIL_PASSWORD). Veja deploy/README.md." >&2
    exit 1
  fi
}

find_anthropic_env() { # imprime o caminho do automation/.env se existir
  local c
  for c in "$ANTHROPIC_ENV_FILE" "$REPO_ROOT/automation/.env" \
           "$(cd "$REPO_ROOT" && dirname "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")/automation/.env"; do
    [ -n "$c" ] && [ -f "$c" ] && { echo "$c"; return; }
  done
}

builder_id() {
  aws ec2 describe-instances --filters "Name=tag:Name,Values=$BUILDER_NAME" "Name=tag:Project,Values=$PROJECT" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text
}

builder_ip() {
  aws ec2 describe-instances --filters "Name=tag:Name,Values=$BUILDER_NAME" "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].PublicIpAddress' --output text
}

SSH_OPTS=(-i "$KEY_FILE" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30)
ssh_b() { ssh "${SSH_OPTS[@]}" "ec2-user@$(builder_ip)" "$@"; }
scp_b() { scp "${SSH_OPTS[@]}" "$@"; }   # uso: scp_b origem... ec2-user@IP:destino (use $(builder_ip))

cluster_status() { aws eks describe-cluster --name "$CLUSTER" --query cluster.status --output text 2>/dev/null || echo ABSENT; }
rds_status() { aws rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null || echo ABSENT; }
rds_endpoint() { aws rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0].Endpoint.Address' --output text; }

# kubectl local (a maquina nao tem): baixa para ~/bin se faltar
export PATH="$PATH:$HOME/bin"
ensure_kubectl() {
  command -v kubectl >/dev/null && return
  mkdir -p "$HOME/bin"
  curl -sL -o "$HOME/bin/kubectl.exe" "https://dl.k8s.io/release/$(curl -sL https://dl.k8s.io/release/stable.txt)/bin/windows/amd64/kubectl.exe"
  chmod +x "$HOME/bin/kubectl.exe"
}

# Certificado autoassinado (RSA 2048, 2 anos; SAN = DNS do ELB; o CN fica curto porque o limite do CN e 64 caracteres e o DNS do ELB tem 70) importado no ACM; reutiliza o existente.
ensure_cert() { # ensure_cert <dns-do-elb> -> imprime o ARN
  local host=$1 arn
  arn="$(cat "$STATE_DIR/cert_arn" 2>/dev/null || true)"
  if [ -n "$arn" ] && aws acm describe-certificate --certificate-arn "$arn" --query Certificate.DomainName --output text 2>/dev/null | grep -qx "$host"; then
    echo "$arn"; return
  fi
  local d="$STATE_DIR/cert"; mkdir -p "$d"
  (cd "$d" && openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 730 -keyout key.pem -out cert.pem \
    -subj "/CN=creator-workbench/O=Creator Workbench" -addext "subjectAltName=DNS:$host" >/dev/null 2>&1) || { echo "openssl falhou" >&2; return 1; }
  arn="$(aws acm import-certificate --certificate "fileb://$(cygpath -m "$d/cert.pem")" --private-key "fileb://$(cygpath -m "$d/key.pem")" \
    --tags Key=Project,Value=$PROJECT --query CertificateArn --output text)"
  echo "$arn" > "$STATE_DIR/cert_arn"
  echo "$arn"
}

# SG proprio do builder: SSH (22) somente do IP publico atual do operador (/32). Imprime o id do SG.
# SG do RDS e DB subnet group: recriados quando a conta foi limpa (antes eram IDs fixos mantidos entre demonstracoes).
ensure_rds_sg() { # imprime o id
  local sg="$SG_RDS"
  if [ -z "$sg" ]; then
    sg="$(aws ec2 create-security-group --group-name "$SG_RDS_NAME" --description "MySQL do Creator Workbench, so de dentro da VPC" --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$PROJECT}]" --query GroupId --output text)"
  fi
  echo "$sg"
}
ensure_db_subnet_group() {
  aws rds describe-db-subnet-groups --db-subnet-group-name "$DB_SUBNET_GROUP" >/dev/null 2>&1 && return 0
  aws rds create-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP" --db-subnet-group-description "Creator Workbench RDS" \
    --subnet-ids ${EKS_SUBNETS//,/ } --tags "Key=Project,Value=$PROJECT" >/dev/null
}

ensure_builder_sg() {
  local vpc sg myip old
  vpc="$VPC_ID"
  sg="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_BUILDER_NAME" "Name=vpc-id,Values=$vpc" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)"
  if [ -z "$sg" ] || [ "$sg" = "None" ]; then
    sg="$(aws ec2 create-security-group --group-name "$SG_BUILDER_NAME" --description "SSH do operador para o builder do Creator Workbench" --vpc-id "$vpc" \
      --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$PROJECT}]" --query GroupId --output text)"
  fi
  myip="$(curl -s -m 10 https://checkip.amazonaws.com | tr -d '[:space:]')"
  [ -n "$myip" ] || { echo "Nao consegui descobrir o IP publico (checkip.amazonaws.com)" >&2; return 1; }
  for old in $(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions[].IpRanges[].CidrIp' --output text); do
    [ "$old" = "$myip/32" ] || aws ec2 revoke-security-group-ingress --group-id "$sg" --protocol tcp --port 22 --cidr "$old" >/dev/null
  done
  aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 22 --cidr "$myip/32" >/dev/null 2>&1 || true
  echo "$sg"
}

# Senha das contas de demonstracao: gerada uma vez por ambiente e guardada em .state/secrets.env (DEMO_PASSWORD). Nunca e impressa.
# 18 letras/digitos + "_" (a politica do app so limita a 72 bytes; "_" nao tem significado especial em shell, SQL ou ssh).
ensure_demo_password() {
  ensure_secrets
  [ -n "$(secret DEMO_PASSWORD || true)" ] && return 0
  local p
  p="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 18)"
  [ "${#p}" -ge 18 ] || { echo "Falha ao gerar a senha de demonstracao" >&2; return 1; }
  [ -z "$(tail -c1 "$STATE_DIR/secrets.env")" ] || echo >> "$STATE_DIR/secrets.env"
  echo "DEMO_PASSWORD=${p}_9" >> "$STATE_DIR/secrets.env"
  log "DEMO_PASSWORD gerada e guardada em deploy/aws/.state/secrets.env"
}

# Hash BCrypt da DEMO_PASSWORD, calculado no builder; a senha segue por stdin (htpasswd -i), nunca na linha de comando.
# Imprime o hash com prefixo $2a$ (o htpasswd gera $2y$, equivalente).
demo_hash() {
  [ -n "$(builder_ip)" ] || { echo "Builder desligado: nao foi possivel calcular o hash" >&2; return 1; }
  ensure_demo_password
  ssh_b 'command -v htpasswd >/dev/null || sudo dnf install -y httpd-tools >/dev/null 2>&1' </dev/null
  local h
  h="$(secret DEMO_PASSWORD | ssh_b 'htpasswd -inBC 10 u' | cut -d: -f2- | tr -d '[:space:]' | sed 's/^[$]2y[$]/$2a$/')"
  case "$h" in '$2a$10$'*) echo "$h" ;; *) echo "Hash BCrypt invalido" >&2; return 1 ;; esac
}

# UPDATE idempotente da senha das 4 contas de demonstracao (usuarios ausentes sao ignorados). Hash e senha do banco seguem por stdin.
set_demo_passwords() {
  local h; h="$(demo_hash)" || return 1
  ssh_b 'bash -s' <<SQL
export MYSQL_PWD='$(secret DB_PASSWORD)'
HASH='$h'
command -v mysql >/dev/null || sudo dnf install -y mariadb105 >/dev/null
mysql -h $(rds_endpoint) -u admin db_tcc -e "UPDATE users SET password='\$HASH' WHERE email IN ('ana.admin@creatorworkbench.test','bia.criadora@creatorworkbench.test','rui.revisor@creatorworkbench.test','admin.sistema@creatorworkbench.test')"
echo "senhas de demonstracao atualizadas"
SQL
}

# Aplica o plano AGENCIA a "Equipe Office Resolve" se a coluna teams.plan existir (idempotente; apos o Flyway do M5).
apply_plans() {
  [ -n "$(builder_ip)" ] || { log "Builder desligado: plano da equipe nao aplicado (rode seed/redeploy com o builder ligado)"; return 0; }
  local h; h="$(demo_hash)" || return 1
  ssh_b 'bash -s' <<SQL
export MYSQL_PWD='$(secret DB_PASSWORD)'
HASH='$h'
command -v mysql >/dev/null || sudo dnf install -y mariadb105 >/dev/null
Q="mysql -h $(rds_endpoint) -u admin -N db_tcc"
if [ "\$(\$Q -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='db_tcc' AND table_name='teams' AND column_name='plan'")" != "0" ]; then
  \$Q -e "INSERT INTO users (email, password, name) SELECT 'admin.sistema@creatorworkbench.test', '\$HASH', 'Admin do Sistema' FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM users WHERE email='admin.sistema@creatorworkbench.test')"
  \$Q -e "UPDATE teams SET plan='AGENCIA', plan_source='MANUAL', plan_expires_at=NULL WHERE name='Equipe Office Resolve'" && echo "plano AGENCIA aplicado (se a equipe existe)"
  # membros de demonstracao direto no banco: POST /teams/{t}/members so cria convite (decisao 22)
  for pair in "bia.criadora@creatorworkbench.test:CREATOR" "rui.revisor@creatorworkbench.test:REVIEWER"; do
    \$Q -e "INSERT INTO team_members (team_id, user_id, role, joined_at) SELECT t.id, u.id, '\${pair##*:}', UTC_TIMESTAMP() FROM teams t JOIN users u ON u.email='\${pair%%:*}' WHERE t.name='Equipe Office Resolve' AND NOT EXISTS (SELECT 1 FROM team_members m WHERE m.team_id=t.id AND m.user_id=u.id)"
    \$Q -e "DELETE i FROM team_invites i JOIN teams t ON t.id=i.team_id WHERE t.name='Equipe Office Resolve' AND i.email='\${pair%%:*}'"
  done
  echo "membros de demonstracao: \$(\$Q -e "SELECT COUNT(*) FROM team_members m JOIN teams t ON t.id=m.team_id WHERE t.name='Equipe Office Resolve'") na equipe"
else
  echo "teams.plan ainda nao existe: nada a fazer"
fi
SQL
}
