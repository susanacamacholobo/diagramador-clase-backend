#!/usr/bin/env bash
#
# Levanta en AWS todo lo que necesitan el backend y el frontend para correr y,
# si termina bien, deja infra/configuracion-github.txt con las variables de
# ambos repositorios e infra/.env.deploy para el primer despliegue del backend.
#
#   ./infra/aws-up.sh
#
# Es secuencial: muestra cada paso y, si uno falla (o lo cortas con Ctrl+C),
# se detiene, dice en que paso fallo y borra todo lo que esta ejecucion
# alcanzo a crear. La cuenta queda como estaba.
#
# Lo que crea, en este orden:
#
#   ECR         dos repositorios de imagenes: backend y frontend
#   IAM         rol y perfil de la instancia (SSM y lectura de ECR)
#   SG          puertos 80 y 443 abiertos; sin 22, se entra por SSM
#   Elastic IP  IP fija
#   EC2         t3.micro con Docker, Docker Compose y 2 GB de swap
#   IAM         un rol OIDC de despliegue para cada repositorio de GitHub
#
# El primer despliegue del backend se hace desde su repositorio con la CLI local.
# Despues, los pipelines despliegan en cada push a main.
# En la instancia corren Caddy (HTTPS), la API, PostgreSQL y el build del
# frontend, todo bajo el mismo dominio.
#
# Dominio: por defecto <ip>.sslip.io, que ya resuelve a la IP de la instancia
# y tiene HTTPS sin tocar ningun DNS. Para usar un dominio propio:
#
#   APP_DOMAIN=midominio.com ./infra/aws-up.sh
#
# y apunta su registro A a la IP que imprime el script antes del primer deploy.
#
# Requisitos: AWS CLI v2 con sesion iniciada (aws login o aws configure).
# En Windows, ejecutalo desde Git Bash.

set -Eeuo pipefail

# Git Bash convierte los argumentos que empiezan por / en rutas de Windows y
# romperia cosas como /aws/service/... o 0.0.0.0/0.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' AWS_PAGER=''

# ===========================================================================
# CONFIGURACION
# ===========================================================================
PROJECT="diagramador"
AWS_REGION="${AWS_REGION:-us-east-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
DISK_GB="${DISK_GB:-20}"
APP_DOMAIN="${APP_DOMAIN:-}"

GH_REPO_BACKEND="susanacamacholobo/diagramador-clase-backend"
GH_REPO_FRONTEND="susanacamacholobo/diagramador-clase-frontend"
# Identificadores inmutables de GitHub para la confianza OIDC.
GH_OWNER_ID=237651024
GH_BACKEND_ID=1504756886
GH_FRONTEND_ID=1504757196
GH_OIDC_HOST="token.actions.githubusercontent.com"

# Los scripts de despliegue (infra/config.sh de cada repositorio) buscan los
# recursos por estos nombres: no los cambies solo aqui.
ECR_BACKEND="$PROJECT-backend"
ECR_FRONTEND="$PROJECT-frontend"
ROLE_NAME="$PROJECT-ec2-role"
PROFILE_NAME="$PROJECT-ec2-profile"
SG_NAME="$PROJECT-sg"
INSTANCE_NAME="$PROJECT"
CI_BACKEND_ROLE="$PROJECT-backend-github-deploy"
CI_FRONTEND_ROLE="$PROJECT-frontend-github-deploy"
TAG="Key=Project,Value=$PROJECT"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_FILE="$DIR/configuracion-github.txt"
BOOTSTRAP_ENV="$DIR/.env.deploy"
TMP_DIR="$(mktemp -d)"

# La terminal de verdad, guardada: si falla un comando con la salida a
# /dev/null, el aviso del fallo y el rollback tienen que verse igual.
exec 3>&1 4>&2

# ===========================================================================
# PANTALLA
# ===========================================================================
if [ -t 1 ]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[1;34m'; D=$'\033[2m'; N=$'\033[0m'
else
  R=''; G=''; Y=''; B=''; D=''; N=''
fi

TOTAL=16
PASO=0
PASO_DESC="antes de empezar"

paso()  { PASO=$((PASO + 1)); PASO_DESC="$1"; printf '\n%s[%2d/%d]%s %s\n' "$B" "$PASO" "$TOTAL" "$N" "$1"; }
ok()    { printf '        %sok%s %s\n' "$G" "$N" "$*"; }
info()  { printf '        %s%s%s\n' "$D" "$*" "$N"; }
falla() { printf '        %s%s%s\n' "$R" "$*" "$N" >&2; exit 1; }

# Todas las llamadas a AWS pasan por aqui: fija la region y la salida en texto,
# y quita los \r que la CLI de Windows deja al final de cada linea (en Git Bash
# acabarian pegados a los ids).
awsc() { ULTIMO_AWS="aws $*"; aws --region "$AWS_REGION" --output text "$@" | tr -d '\r'; }
ULTIMO_AWS=""

# La CLI de Windows no entiende las rutas /tmp/... de Git Bash.
archivo_cli() {
  if command -v cygpath >/dev/null 2>&1; then echo "file://$(cygpath -w "$1")"; else echo "file://$1"; fi
}

vacio() { [ -z "$1" ] || [ "$1" = "None" ]; }

rand_hex() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex "$1"
  else node -e "console.log(require('crypto').randomBytes($1).toString('hex'))"; fi
}

# ===========================================================================
# DESHACER SI ALGO FALLA
# ===========================================================================
# Cada recurso, nada mas crearse, apunta aqui como se borra. Si el script se
# corta, al_salir los borra en orden inverso: lo ultimo creado, primero.
DESHACER=()
PENDIENTES=()
TERMINADO=0
ERROR_EN=""

deshecho()    { printf '        %sborrado%s %s\n' "$G" "$N" "$1"; }
no_deshecho() { printf '        %sNO se pudo borrar%s %s\n' "$R" "$N" "$1"; PENDIENTES+=("$1"); }

borrar_ecr() {
  if awsc ecr delete-repository --repository-name "$1" --force >/dev/null; then
    deshecho "repositorio ECR $1"
  else
    no_deshecho "repositorio ECR $1"
  fi
}

borrar_rol() {
  local arn
  for arn in $(awsc iam list-attached-role-policies --role-name "$ROLE_NAME" \
                 --query 'AttachedPolicies[].PolicyArn' 2>/dev/null); do
    awsc iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn "$arn" >/dev/null
  done
  if awsc iam delete-role --role-name "$ROLE_NAME" >/dev/null; then
    deshecho "rol IAM $ROLE_NAME"
  else
    no_deshecho "rol IAM $ROLE_NAME"
  fi
}

borrar_perfil() {
  awsc iam remove-role-from-instance-profile --instance-profile-name "$PROFILE_NAME" \
    --role-name "$ROLE_NAME" >/dev/null 2>&1
  if awsc iam delete-instance-profile --instance-profile-name "$PROFILE_NAME" >/dev/null; then
    deshecho "perfil de instancia $PROFILE_NAME"
  else
    no_deshecho "perfil de instancia $PROFILE_NAME"
  fi
}

# La interfaz de red de la instancia tarda un poco en soltarse tras terminarla.
borrar_sg() {
  local i
  for i in $(seq 1 18); do
    if awsc ec2 delete-security-group --group-id "$1" >/dev/null 2>&1; then
      deshecho "security group $1"; return 0
    fi
    info "el security group sigue en uso, reintento en 10s ($i/18)"
    sleep 10
  done
  no_deshecho "security group $1"
}

# Una Elastic IP sin liberar se sigue cobrando aunque no tenga instancia.
liberar_eip() {
  local i asoc
  asoc="$(awsc ec2 describe-addresses --allocation-ids "$1" \
            --query 'Addresses[0].AssociationId' 2>/dev/null)"
  if ! vacio "$asoc"; then
    awsc ec2 disassociate-address --association-id "$asoc" >/dev/null 2>&1
  fi
  for i in $(seq 1 6); do
    if awsc ec2 release-address --allocation-id "$1" >/dev/null 2>&1; then
      deshecho "Elastic IP $1"; return 0
    fi
    sleep 5
  done
  no_deshecho "Elastic IP $1"
}

terminar_instancia() {
  info "terminando la instancia $1 (1-2 minutos)"
  if awsc ec2 terminate-instances --instance-ids "$1" >/dev/null \
     && awsc ec2 wait instance-terminated --instance-ids "$1"; then
    deshecho "instancia EC2 $1 (con su disco)"
  else
    no_deshecho "instancia EC2 $1"
  fi
}

borrar_rol_ci() {
  awsc iam delete-role-policy --role-name "$1" --policy-name "$2" >/dev/null 2>&1
  if awsc iam delete-role --role-name "$1" >/dev/null; then
    deshecho "rol IAM $1"
  else
    no_deshecho "rol IAM $1"
  fi
}

borrar_proveedor_oidc() {
  if awsc iam delete-open-id-connect-provider --open-id-connect-provider-arn "$1" >/dev/null; then
    deshecho "proveedor OIDC $1"
  else
    no_deshecho "proveedor OIDC $1"
  fi
}

al_salir() {
  local codigo=$? i
  exec 1>&3 2>&4
  rm -rf "$TMP_DIR"
  if [ "$TERMINADO" = 1 ]; then return 0; fi

  # A partir de aqui nada puede cortar la limpieza.
  trap '' INT TERM
  trap - ERR
  set +eEu
  if [ "$codigo" = 0 ]; then codigo=1; fi
  rm -f "$OUT_FILE.tmp"
  if [ -n "${ENV_TEMP:-}" ]; then rm -f "$ENV_TEMP"; fi

  printf '\n%s==============================================================================%s\n' "$R" "$N"
  printf '%s FALLO en el paso %d/%d: %s%s\n' "$R" "$PASO" "$TOTAL" "$PASO_DESC" "$N"
  if [ "$codigo" = 130 ]; then
    printf ' Cancelado con Ctrl+C.\n'
  elif [ -n "$ERROR_EN" ]; then
    printf ' Comando que fallo: %s\n' "$(printf '%s' "$ERROR_EN" | head -1 | cut -c1-160)"
    printf ' El mensaje de AWS, si lo hay, esta justo encima de este recuadro.\n'
  fi
  printf '%s==============================================================================%s\n' "$R" "$N"

  if [ ${#DESHACER[@]} -eq 0 ]; then
    printf '\nTodavia no se habia creado nada en AWS: no hay nada que deshacer.\n'
  else
    printf '\n%sDeshaciendo lo creado (%d recursos, del ultimo al primero). No cierres la terminal.%s\n' \
      "$Y" "${#DESHACER[@]}" "$N"
    for (( i=${#DESHACER[@]}-1; i>=0; i-- )); do
      eval "${DESHACER[$i]}"
    done
    if [ ${#PENDIENTES[@]} -eq 0 ]; then
      printf '\n%sListo: se borro todo lo que esta ejecucion habia creado. La cuenta quedo como estaba.%s\n' "$G" "$N"
    else
      printf '\n%sNo se pudo borrar:%s\n' "$R" "$N"
      printf '  - %s\n' "${PENDIENTES[@]}"
      printf '\nReintentalo con ./infra/aws-down.sh --yes, que borra por nombre todo lo del proyecto.\n'
    fi
  fi
  exit "$codigo"
}

# Se queda con el primer comando que fallo. Si fue dentro de awsc, la llamada
# a AWS completa dice mas que la linea del pipe.
trap 'if [ -z "$ERROR_EN" ]; then
        if [ "${FUNCNAME[0]:-}" = awsc ]; then ERROR_EN="$ULTIMO_AWS"
        else ERROR_EN="linea $LINENO: $BASH_COMMAND"; fi
      fi' ERR
trap 'exit 130' INT TERM
trap al_salir EXIT

# ===========================================================================
# 1. CLI Y SESION
# ===========================================================================
paso "Comprobando la CLI de AWS y tu sesion"
command -v aws >/dev/null 2>&1 \
  || falla "no encuentro el comando 'aws'. Instala la AWS CLI v2 y abre una terminal nueva."
info "$(aws --version 2>&1 | tr -d '\r')"
IDENTIDAD="$(awsc sts get-caller-identity --query '[Account,Arn]')" \
  || falla "la CLI no tiene una sesion valida. Ejecuta 'aws login' (o 'aws configure') y vuelve a lanzar el script."
ACCOUNT="$(cut -f1 <<<"$IDENTIDAD")"
ok "cuenta $ACCOUNT como $(cut -f2 <<<"$IDENTIDAD")"
ok "region $AWS_REGION"

# ===========================================================================
# 2. RESTOS DE UNA EJECUCION ANTERIOR
# ===========================================================================
# Si ya existe algo con estos nombres no lo creo esta ejecucion, asi que ni se
# reutiliza ni se borra: se para antes de crear nada.
paso "Comprobando que no quede nada de una ejecucion anterior"
EXISTENTES=()
for repo in "$ECR_BACKEND" "$ECR_FRONTEND"; do
  if awsc ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then
    EXISTENTES+=("repositorio ECR $repo")
  fi
done
if awsc iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  EXISTENTES+=("rol IAM $ROLE_NAME")
fi
if awsc iam get-instance-profile --instance-profile-name "$PROFILE_NAME" >/dev/null 2>&1; then
  EXISTENTES+=("perfil de instancia $PROFILE_NAME")
fi
for rol_ci in "$CI_BACKEND_ROLE" "$CI_FRONTEND_ROLE"; do
  if awsc iam get-role --role-name "$rol_ci" >/dev/null 2>&1; then
    EXISTENTES+=("rol IAM $rol_ci")
  fi
done
if awsc iam get-user --user-name "$PROJECT-ci" >/dev/null 2>&1; then
  EXISTENTES+=("usuario IAM anterior $PROJECT-ci")
fi
SGS="$(awsc ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
         --query 'SecurityGroups[].GroupId')"
if [ -n "$SGS" ]; then EXISTENTES+=("security group $SGS"); fi
INSTANCIAS="$(awsc ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId')"
if [ -n "$INSTANCIAS" ]; then EXISTENTES+=("instancia EC2 $INSTANCIAS"); fi
IPS="$(awsc ec2 describe-addresses --filters "Name=tag:Name,Values=$INSTANCE_NAME" \
         --query 'Addresses[].PublicIp')"
if [ -n "$IPS" ]; then EXISTENTES+=("Elastic IP $IPS"); fi

if [ ${#EXISTENTES[@]} -gt 0 ]; then
  for e in "${EXISTENTES[@]}"; do info "ya existe: $e"; done
  falla "hay recursos del proyecto de una ejecucion anterior. Borralos con ./infra/aws-down.sh y vuelve a lanzar este script."
fi
ok "la cuenta esta limpia"

# ===========================================================================
# 3. RED
# ===========================================================================
paso "Buscando la VPC y la subred publica por defecto"
VPC_ID="$(awsc ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId')"
if vacio "$VPC_ID"; then
  falla "no hay VPC por defecto en $AWS_REGION. Creala en la consola: VPC > Acciones > Crear VPC predeterminada."
fi
# Ordenadas por zona: us-east-1e no tiene instancias t3 y no debe salir primera.
SUBNET_ID="$(awsc ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" Name=default-for-az,Values=true \
  --query 'sort_by(Subnets, &AvailabilityZone)[0].SubnetId')"
if vacio "$SUBNET_ID"; then falla "la VPC $VPC_ID no tiene subredes por defecto"; fi
ok "VPC $VPC_ID, subred $SUBNET_ID"

# ===========================================================================
# 4. SECRETOS DE LA APLICACION
# ===========================================================================
paso "Generando los secretos de la aplicacion"
POSTGRES_PASSWORD="$(rand_hex 24)"
JWT_SECRET="$(rand_hex 48)"
ok "POSTGRES_PASSWORD y JWT_SECRET aleatorios"

# La clave de OpenAI: la del entorno o, si no, la del .env de desarrollo.
OPENAI_API_KEY="${OPENAI_API_KEY:-}"
ORIGEN_OPENAI="la variable de entorno OPENAI_API_KEY"
if [ -z "$OPENAI_API_KEY" ] && [ -f "$DIR/../.env" ]; then
  OPENAI_API_KEY="$(awk '/^OPENAI_API_KEY=/{sub(/^[^=]*=/, ""); print; exit}' "$DIR/../.env" | tr -d '\r" ')"
  ORIGEN_OPENAI="el .env del backend"
fi
if [ -n "$OPENAI_API_KEY" ]; then
  ok "OPENAI_API_KEY tomada de $ORIGEN_OPENAI"
else
  info "sin OPENAI_API_KEY: la app funciona, pero la IA respondera 503 hasta que la agregues"
fi

# ===========================================================================
# 5-6. ECR
# ===========================================================================
# Con la politica de ciclo de vida, cada push no deja una imagen mas para
# siempre: se guardan las 5 ultimas.
crear_ecr() {
  local uri
  uri="$(awsc ecr create-repository --repository-name "$1" --tags "$TAG" \
           --query 'repository.repositoryUri')"
  DESHACER+=("borrar_ecr $1")
  awsc ecr put-lifecycle-policy --repository-name "$1" \
    --lifecycle-policy-text '{"rules":[{"rulePriority":1,"description":"Conservar las 5 ultimas","selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":5},"action":{"type":"expire"}}]}' \
    >/dev/null
  ok "$uri"
}

paso "Creando el repositorio de imagenes del backend ($ECR_BACKEND)"
crear_ecr "$ECR_BACKEND"

paso "Creando el repositorio de imagenes del frontend ($ECR_FRONTEND)"
crear_ecr "$ECR_FRONTEND"

# ===========================================================================
# 7-8. ROL Y PERFIL DE LA INSTANCIA
# ===========================================================================
paso "Creando el rol IAM de la instancia ($ROLE_NAME)"
awsc iam create-role --role-name "$ROLE_NAME" --tags "$TAG" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
  >/dev/null
DESHACER+=("borrar_rol")
# SSM: el CI ejecuta los despliegues por aqui, sin SSH. ECR: bajar las imagenes.
awsc iam attach-role-policy --role-name "$ROLE_NAME" \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null
awsc iam attach-role-policy --role-name "$ROLE_NAME" \
  --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly >/dev/null
ok "rol con permisos de SSM y de lectura de ECR"

paso "Creando el perfil de instancia ($PROFILE_NAME)"
awsc iam create-instance-profile --instance-profile-name "$PROFILE_NAME" --tags "$TAG" >/dev/null
DESHACER+=("borrar_perfil")
awsc iam add-role-to-instance-profile --instance-profile-name "$PROFILE_NAME" \
  --role-name "$ROLE_NAME" >/dev/null
ok "perfil con el rol $ROLE_NAME"

# ===========================================================================
# 9. SECURITY GROUP
# ===========================================================================
paso "Creando el security group ($SG_NAME)"
SG_ID="$(awsc ec2 create-security-group --group-name "$SG_NAME" \
  --description "HTTP y HTTPS de $PROJECT" --vpc-id "$VPC_ID" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$SG_NAME},{$TAG}]" \
  --query 'GroupId')"
DESHACER+=("borrar_sg $SG_ID")
# El 80 lo necesita Let's Encrypt para validar el dominio, y redirige a HTTPS.
for puerto in 80 443; do
  awsc ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --protocol tcp --port "$puerto" --cidr 0.0.0.0/0 >/dev/null
done
ok "$SG_ID con los puertos 80 y 443 abiertos"

# ===========================================================================
# 10. ELASTIC IP
# ===========================================================================
paso "Reservando una IP publica fija (Elastic IP)"
EIP="$(awsc ec2 allocate-address --domain vpc \
  --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=$INSTANCE_NAME},{$TAG}]" \
  --query '[AllocationId,PublicIp]')"
ALLOC_ID="$(cut -f1 <<<"$EIP")"
PUBLIC_IP="$(cut -f2 <<<"$EIP")"
DESHACER+=("liberar_eip $ALLOC_ID")
DOMINIO_PROPIO=1
if [ -z "$APP_DOMAIN" ]; then
  APP_DOMAIN="${PUBLIC_IP//./-}.sslip.io"
  DOMINIO_PROPIO=0
fi
ok "$PUBLIC_IP ($ALLOC_ID)"
ok "la aplicacion quedara en https://$APP_DOMAIN"

# ===========================================================================
# 11. INSTANCIA
# ===========================================================================
paso "Lanzando la instancia EC2 ($INSTANCE_TYPE, Amazon Linux 2023, ${DISK_GB} GB)"
AMI_ID="$(awsc ssm get-parameter \
  --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query 'Parameter.Value')"
info "imagen $AMI_ID"

# Lo ejecuta cloud-init una sola vez, en el primer arranque. El paso 15
# comprueba que termino bien.
cat > "$TMP_DIR/user-data.sh" <<USERDATA
#!/bin/bash
set -euxo pipefail
dnf install -y docker
mkdir -p /usr/local/lib/docker/cli-plugins
curl -fsSL --retry 5 -o /usr/local/lib/docker/cli-plugins/docker-compose \\
  https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64
chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
systemctl enable --now docker
usermod -aG docker ec2-user
# 1 GB de RAM para Node, PostgreSQL y Caddy: con 2 GB de swap el arranque con
# migraciones no mata contenedores.
dd if=/dev/zero of=/swapfile bs=1M count=2048
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
mkdir -p /opt/$PROJECT
USERDATA

# Recien creado, el perfil puede tardar unos segundos en ser visible para EC2.
INSTANCE_ID=""
for intento in $(seq 1 12); do
  if INSTANCE_ID="$(awsc ec2 run-instances \
      --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
      --subnet-id "$SUBNET_ID" --security-group-ids "$SG_ID" \
      --iam-instance-profile "Name=$PROFILE_NAME" \
      --metadata-options "HttpTokens=required,HttpPutResponseHopLimit=1" \
      --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$DISK_GB,VolumeType=gp3,DeleteOnTermination=true}" \
      --user-data "$(archivo_cli "$TMP_DIR/user-data.sh")" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$INSTANCE_NAME},{$TAG}]" \
      --query 'Instances[0].InstanceId' 2>"$TMP_DIR/error.txt")"; then
    break
  fi
  if grep -qi 'instance profile' "$TMP_DIR/error.txt"; then
    INSTANCE_ID=""
    info "IAM todavia no propago el perfil, reintento en 10s ($intento/12)"
    sleep 10
    continue
  fi
  cat "$TMP_DIR/error.txt" >&2
  falla "AWS rechazo el lanzamiento de la instancia (mensaje arriba)"
done
if vacio "$INSTANCE_ID"; then falla "IAM no propago el perfil de la instancia en 2 minutos"; fi
DESHACER+=("terminar_instancia $INSTANCE_ID")
ok "instancia $INSTANCE_ID lanzada"

# ===========================================================================
# 12. ARRANQUE E IP
# ===========================================================================
paso "Esperando a que la instancia arranque y asociando la IP"
awsc ec2 wait instance-running --instance-ids "$INSTANCE_ID"
ok "instancia en marcha"
awsc ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" >/dev/null
ok "IP $PUBLIC_IP asociada"

# ===========================================================================
# 13. IDENTIDAD DEL CI
# ===========================================================================
paso "Configurando GitHub Actions con OIDC"
PROVEEDOR_OIDC="arn:aws:iam::$ACCOUNT:oidc-provider/$GH_OIDC_HOST"
OIDC_EXISTENTE="$(awsc iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?Arn=='$PROVEEDOR_OIDC'].Arn | [0]")"
if vacio "$OIDC_EXISTENTE"; then
  awsc iam create-open-id-connect-provider --url "https://$GH_OIDC_HOST" \
    --client-id-list sts.amazonaws.com >/dev/null
  DESHACER+=("borrar_proveedor_oidc '$PROVEEDOR_OIDC'")
else
  AUDIENCIA_STS="$(awsc iam get-open-id-connect-provider \
    --open-id-connect-provider-arn "$PROVEEDOR_OIDC" --query "contains(ClientIDList, 'sts.amazonaws.com')")"
  [[ "$AUDIENCIA_STS" == True || "$AUDIENCIA_STS" == true ]] \
    || falla "el proveedor OIDC de GitHub existente requiere la audiencia sts.amazonaws.com"
fi

crear_rol_ci() {
  local rol="$1" repo_github="$2" repo_id="$3" repo_ecr="$4" politica="$5"
  local sujeto="repo:${repo_github%/*}@$GH_OWNER_ID/${repo_github#*/}@$repo_id:ref:refs/heads/main"

  cat > "$TMP_DIR/confianza-ci.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "$PROVEEDOR_OIDC" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": { "StringEquals": {
      "$GH_OIDC_HOST:aud": "sts.amazonaws.com",
      "$GH_OIDC_HOST:sub": "$sujeto"
    } }
  }]
}
JSON
  awsc iam create-role --role-name "$rol" --tags "$TAG" \
    --assume-role-policy-document "$(archivo_cli "$TMP_DIR/confianza-ci.json")" >/dev/null
  DESHACER+=("borrar_rol_ci '$rol' '$politica'")

  cat > "$TMP_DIR/politica-ci.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    { "Sid": "AutenticarseEnECR", "Effect": "Allow",
      "Action": "ecr:GetAuthorizationToken", "Resource": "*" },
    { "Sid": "SubirImagenes", "Effect": "Allow",
      "Action": [ "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage",
                  "ecr:CompleteLayerUpload", "ecr:DescribeRepositories",
                  "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload",
                  "ecr:PutImage", "ecr:UploadLayerPart" ],
      "Resource": "arn:aws:ecr:$AWS_REGION:$ACCOUNT:repository/$repo_ecr" },
    { "Sid": "EncontrarLaInstancia", "Effect": "Allow",
      "Action": [ "ec2:DescribeInstances", "ssm:DescribeInstanceInformation",
                  "sts:GetCallerIdentity" ],
      "Resource": "*" },
    { "Sid": "DesplegarSoloEnEstaInstancia", "Effect": "Allow",
      "Action": "ssm:SendCommand",
      "Resource": [ "arn:aws:ec2:$AWS_REGION:$ACCOUNT:instance/$INSTANCE_ID",
                    "arn:aws:ssm:$AWS_REGION::document/AWS-RunShellScript" ] },
    { "Sid": "LeerElResultado", "Effect": "Allow",
      "Action": [ "ssm:GetCommandInvocation", "ssm:ListCommandInvocations" ],
      "Resource": "*" }
  ]
}
JSON
  awsc iam put-role-policy --role-name "$rol" --policy-name "$politica" \
    --policy-document "$(archivo_cli "$TMP_DIR/politica-ci.json")" >/dev/null
  ok "$repo_github (main): $rol, ECR $repo_ecr, EC2 $INSTANCE_ID"
}

crear_rol_ci "$CI_BACKEND_ROLE" "$GH_REPO_BACKEND" "$GH_BACKEND_ID" "$ECR_BACKEND" "$PROJECT-backend-deploy"
crear_rol_ci "$CI_FRONTEND_ROLE" "$GH_REPO_FRONTEND" "$GH_FRONTEND_ID" "$ECR_FRONTEND" "$PROJECT-frontend-deploy"

# ===========================================================================
# 14. SSM
# ===========================================================================
paso "Esperando a que la instancia se conecte a SSM (1-3 minutos)"
CONECTADA=0
for intento in $(seq 1 60); do
  n="$(awsc ssm describe-instance-information \
         --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
         --query 'length(InstanceInformationList)' 2>/dev/null || echo 0)"
  if [ "$n" = "1" ]; then CONECTADA=1; break; fi
  if [ $((intento % 3)) = 0 ]; then info "todavia no aparece ($((intento * 10))s)"; fi
  sleep 10
done
if [ "$CONECTADA" != 1 ]; then
  falla "la instancia no se conecto a SSM en 10 minutos (sin eso los pipelines no pueden desplegar)"
fi
ok "instancia conectada: los pipelines ya pueden ejecutar comandos en ella"

# ===========================================================================
# 15. DOCKER
# ===========================================================================
paso "Esperando a que la instancia termine de instalar Docker"
cat > "$TMP_DIR/verificar.sh" <<'VERIF'
cloud-init status --wait >/dev/null 2>&1 || true
if ! systemctl is-active --quiet docker || ! docker compose version >/dev/null 2>&1; then
  echo "La instalacion no termino bien. Final de /var/log/cloud-init-output.log:"
  tail -n 30 /var/log/cloud-init-output.log
  exit 1
fi
docker --version
docker compose version
free -m | awk '/^Swap:/ {print "Swap: " $2 " MB"}'
VERIF
printf '{"commands":["echo %s | base64 -d | bash"]}' "$(base64 < "$TMP_DIR/verificar.sh" | tr -d '\n')" \
  > "$TMP_DIR/ssm.json"
CMD_ID="$(awsc ssm send-command --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript --comment "verificar Docker" \
  --parameters "$(archivo_cli "$TMP_DIR/ssm.json")" \
  --query 'Command.CommandId')"
info "comando SSM $CMD_ID"

ESTADO="Pending"
for intento in $(seq 1 90); do
  ESTADO="$(awsc ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
              --query 'Status' 2>/dev/null || echo Pending)"
  case "$ESTADO" in
    Pending|InProgress|Delayed) sleep 10 ;;
    *) break ;;
  esac
done
SALIDA="$(awsc ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
            --query '[StandardOutputContent,StandardErrorContent]' 2>/dev/null || true)"
printf '%s\n' "$SALIDA" | sed 's/[[:space:]]*$//; /^$/d; s/^/        | /'
if [ "$ESTADO" != "Success" ]; then
  falla "la instalacion de Docker en la instancia no termino bien (estado: $ESTADO)"
fi
ok "Docker y Docker Compose listos"

# ===========================================================================
# 16. CONFIGURACION DEL DESPLIEGUE
# ===========================================================================
paso "Guardando la configuracion de despliegue"

ENV_TEMP="$(mktemp "$DIR/.env.deploy.XXXXXX")"
printf 'POSTGRES_PASSWORD=%s\nJWT_SECRET=%s\nOPENAI_API_KEY=%s\n' \
  "$POSTGRES_PASSWORD" "$JWT_SECRET" "$OPENAI_API_KEY" > "$ENV_TEMP"

if [ "$DOMINIO_PROPIO" = 1 ]; then
  NOTA_DNS="Configura el registro A de $APP_DOMAIN para que apunte a $PUBLIC_IP."
else
  NOTA_DNS="$APP_DOMAIN ya resuelve a $PUBLIC_IP."
fi

cat > "$OUT_FILE.tmp" <<GUIA
Configuracion de despliegue de $PROJECT
Aplicacion: https://$APP_DOMAIN
API: https://$APP_DOMAIN/api/health

Crea o actualiza estas variables de repositorio en Settings > Secrets and
variables > Actions > Variables, en ambos repositorios:

  https://github.com/$GH_REPO_BACKEND/settings/variables/actions
  https://github.com/$GH_REPO_FRONTEND/settings/variables/actions

  AWS_ACCOUNT_ID=$ACCOUNT
  AWS_REGION=$AWS_REGION
  APP_DOMAIN=$APP_DOMAIN

GitHub Actions usa OIDC con los roles $CI_BACKEND_ROLE y $CI_FRONTEND_ROLE.
Los secretos de la aplicacion quedan en $BOOTSTRAP_ENV y se usan desde tu equipo.

Primer despliegue de la instancia nueva:
  1. $NOTA_DNS
  2. Con Docker y la sesion de AWS activos, ejecuta en la raiz de
     https://github.com/$GH_REPO_BACKEND:
       APP_DOMAIN='$APP_DOMAIN' AWS_REGION='$AWS_REGION' ENV_FILE='./infra/.env.deploy' bash infra/aws-deploy.sh
  3. En https://github.com/$GH_REPO_FRONTEND/actions ejecuta "Desplegar frontend"
     sobre main. Espera que termine y abre https://$APP_DOMAIN.

Los siguientes pushes a main despliegan desde GitHub. El backend conserva
la configuracion y los secretos que se instalaron en el primer despliegue.
GUIA

mv "$ENV_TEMP" "$BOOTSTRAP_ENV"
mv "$OUT_FILE.tmp" "$OUT_FILE"
ok "configuracion y secretos locales escritos"

TERMINADO=1

cat <<FIN

${G}==============================================================================
 Infraestructura lista
==============================================================================${N}

  Aplicacion   https://$APP_DOMAIN   (responde despues del primer deploy)
  Instancia    $INSTANCE_ID  ($INSTANCE_TYPE, IP $PUBLIC_IP)

  Secretos de GitHub, separados por repositorio, con nombre y valor:

    ${B}$OUT_FILE${N}

  Siguiente paso: cargarlos en GitHub y hacer push a main, primero en el
  backend y despues en el frontend. Los pasos estan al final del archivo.
FIN
