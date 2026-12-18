# Prueba: Terraform desde GitHub, ejecutado en CodeBuild

Despliega una EC2 pequeña en **una cuenta de AWS**. GitHub Actions no ejecuta Terraform: sube el código a S3 y lanza un build de
CodeBuild dentro de tu VPC, cuyos logs ve en el propio job. Cada `apply` espera a que alguien lo apruebe y aplica exactamente el plan
aprobado.

No se registra ningún runner en GitHub ni hace falta conectar CodeBuild con GitHub. Por eso sirve también con repositorios públicos.

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub Actions
  participant S as Bucket S3
  participant C as CodeBuild en la VPC
  participant A as AWS
  P->>G: merge a main
  Note over G: job plan, rol terraform-plan
  G->>S: sube el código
  G->>C: StartBuild terraform-plan
  C->>A: terraform plan
  C->>S: guarda plan.zip (código y tfplan)
  C-->>G: logs y resultado
  Note over G: anota la huella SHA-256
  G-->>P: pide aprobación
  P->>G: Approve and deploy
  Note over G: job apply, rol terraform-apply
  S->>G: descarga plan.zip y comprueba la huella
  G->>C: StartBuild terraform-apply
  C->>A: terraform apply tfplan
  C-->>G: logs y resultado
```

**Coste:** unos céntimos. CodeBuild cobra 0,005 USD por minuto y cada build tarda 1 o 2 minutos. La EC2 `t4g.micro` cuesta 0,0092 USD
por hora mientras exista. No se cuenta la NAT, que la VPC ya debe tener.

## Qué hay en el repositorio

| Ruta | Qué es |
|---|---|
| `bootstrap/account-baseline.yaml` | lo que tiene que existir antes: proveedor OIDC de GitHub, bucket de state y roles `terraform-plan` y `terraform-apply` |
| `platform/runner/` | los proyectos de CodeBuild `terraform-plan` y `terraform-apply`, dentro de la VPC |
| `stacks/app/` | la prueba: una EC2 sin IP pública ni puertos abiertos |
| `accounts/dev.*` | los valores de la cuenta |
| `.github/workflows/terraform.yml` | plan, aprobación y apply en una máquina de GitHub; lo usa `platform.yml` |
| `.github/workflows/terraform-private.yml` | lo mismo, pero lanzando CodeBuild; lo usa `app.yml` |
| `.github/workflows/platform.yml` | crea los proyectos de CodeBuild |
| `.github/workflows/app.yml` | despliega la EC2 a través de CodeBuild |

## Requisitos

- **AWS:** credenciales de administrador en la AWS CLI v2, con la región configurada. Una VPC con al menos una **subred privada que
  salga a Internet por una NAT**. La subred tiene que ser de la propia cuenta: CodeBuild no admite VPC compartidas.
- **La cuenta no puede tener ya la prueba del otro repositorio** (CodeBuild como runner). Las dos usan los mismos roles, el mismo bucket y
  el mismo state de la EC2: si la hiciste, sigue antes su apartado de limpieza.
- **GitHub:** la aprobación obligatoria funciona en **repos públicos** con cualquier plan y en **privados con Enterprise**. Con un repo
  privado en Pro o Team, la prueba funciona igual, pero el `apply` no se detiene a esperar a nadie.
- **Herramientas:** `git`, `gh` con sesión iniciada y Terraform 1.17.3. Terraform solo hace falta en local para limpiar.

En los comandos, cambia `ORG/REPO` por tu organización o usuario y el nombre del repositorio. Todos se lanzan desde la raíz del
repositorio.

## 1. Crear el repositorio en GitHub

Sin subir nada todavía. Usa `--public` en vez de `--private` si quieres probar la aprobación sin Enterprise:

```bash
git init -b main
gh repo create ORG/REPO --private --source . --remote origin
```

## 2. Crear la base en la cuenta

El rol de GitHub solo se puede asumir desde este repositorio. El identificador exacto se lee de GitHub:

```bash
SUB=$(gh api repos/ORG/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix)
echo "$SUB"    # repo:ORG/REPO, o un formato con IDs en repos nuevos
```

¿La cuenta ya tiene el proveedor OIDC de GitHub? Solo puede haber uno:

```bash
aws iam list-open-id-connect-providers --output text | grep -c token.actions.githubusercontent.com
```

Si sale `0`, crea la base así. Si sale `1`, añade `CreateOidcProvider=false` al final del comando:

```bash
aws cloudformation deploy --stack-name terraform-baseline \
  --template-file bootstrap/account-baseline.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides GitHubSubject="$SUB" EnvironmentName=dev
```

## 3. Rellenar los valores de la cuenta

Cambia `VPC_ID` y `SUBNETS` por los tuyos. Las subredes van entre comillas y separadas por comas:

```bash
VPC_ID=vpc-0123456789abcdef0
SUBNETS='"subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"'
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGION=$(aws configure get region)

sed -i \
  -e "s|__ACCOUNT_ID__|$ACCOUNT_ID|g" -e "s|__REGION__|$REGION|g" \
  -e "s|__VPC_ID__|$VPC_ID|g" -e "s|__SUBNET_IDS__|$SUBNETS|g" \
  accounts/* .github/workflows/*.yml

grep -rn __ accounts .github    # no debe salir nada
```

## 4. Crear el environment de aprobación

**En un repo público, o privado con Enterprise**, con un aprobador. El `id` sale de `gh api users/TU_USUARIO --jq .id`.
`prevent_self_review` queda a `false` para que puedas aprobar tú mismo en la prueba:

```bash
gh api -X PUT repos/ORG/REPO/environments/dev --input - <<'JSON'
{"reviewers": [{"type": "User", "id": 1234567}], "prevent_self_review": false}
JSON
```

Después, en *Settings → Environments → dev*, desmarca *Allow administrators to bypass configured protection rules*.

**En un repo privado con Pro o Team**, el environment sin aprobador:

```bash
gh api -X PUT repos/ORG/REPO/environments/dev
```

## 5. Subir el código y crear los proyectos de CodeBuild

```bash
git add -A && git commit -m "Terraform lanzado en CodeBuild" && git push -u origin main
```

El push lanza dos workflows:

- **`app` falla en el job `plan`** con `ResourceNotFoundException`, porque el proyecto `terraform-plan` todavía no existe. Es lo
  esperado: se relanza en el paso 6.
- **`platform`** calcula su plan en una máquina de GitHub. En *Actions → platform*, abre el job `plan`: debe crear los proyectos
  `terraform-plan` y `terraform-apply`, sus log groups y el security group `terraform-runner`. Pulsa *Review deployments* y aprueba.

Cuando termine, los dos proyectos tienen que existir:

```bash
aws codebuild batch-get-projects --names terraform-plan terraform-apply \
  --query 'projects[].[name,serviceRole,vpcConfig.vpcId]' --output text
```

## 6. Desplegar la EC2 a través de CodeBuild

```bash
gh workflow run app.yml --ref main
```

1. Mira el job `plan`. El log de CodeBuild aparece en el propio job, y abajo debe decir `Plan: 1 to add`.
2. Aprueba en *Review deployments*. El job `apply` comprueba la huella del plan y lanza el build `terraform-apply`.
3. Comprueba la instancia:

   ```bash
   aws ec2 describe-instances --filters Name=tag:Name,Values=terraform-test Name=instance-state-name,Values=running \
     --query 'Reservations[].Instances[].[InstanceId,SubnetId,PrivateIpAddress]' --output text
   ```

4. Comprueba que el build corrió dentro de la VPC:

   ```bash
   BUILD=$(aws codebuild list-builds-for-project --project-name terraform-apply --query 'ids[0]' --output text)
   aws codebuild batch-get-builds --ids "$BUILD" --query 'builds[0].[buildStatus,vpcConfig.vpcId]' --output text
   ```

## 7. Probar el flujo con un pull request

Ahora sí, protege `main`:

```bash
gh api -X PUT repos/ORG/REPO/branches/main/protection --input - <<'JSON'
{"required_pull_request_reviews": {"required_approving_review_count": 0},
 "enforce_admins": true, "required_status_checks": null, "restrictions": null}
JSON
```

Cambia el nombre de la instancia y abre un pull request:

```bash
git switch -c rename
sed -i 's/Name = "terraform-test"/Name = "terraform-test-2"/' stacks/app/main.tf
git commit -am "Renombra la EC2" && git push -u origin rename
gh pr create --fill
```

En el pull request solo corre `plan`, también en CodeBuild, y debe mostrar `1 to change`. Mézclalo con `gh pr merge --squash`:
`main` vuelve a calcular el plan, espera tu aprobación y lo aplica.

**Prueba también el rechazo.** Lanza `gh workflow run app.yml --ref main` y pulsa *Reject*: no se aplica nada, y el proyecto
`terraform-apply` no tiene ningún build nuevo.

## Si algo falla

| Síntoma | Causa probable |
|---|---|
| `ResourceNotFoundException` al lanzar el build | todavía no se ha aplicado `platform` (paso 5) |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | el `sub` no coincide: repite el paso 2 con el valor que devuelve `gh api` |
| `apply` falla con `AccessDenied` y `plan` no | el job no tiene el environment `dev`, o no viene de `main` |
| El build falla al crear la interfaz de red, o no descarga nada | la subred no sale a Internet por una NAT, o es de una VPC compartida |
| `Saved plan is stale` | algo cambió el state después del plan: relanza el workflow |
| `sha256sum` dice `FAILED` | el `plan.zip` de S3 no es el que se aprobó: no se aplica, y está bien que falle |
| El `apply` se lanza sin esperar | el repo es privado sin Enterprise, o el environment no tiene aprobador |
| Un pull request desde un fork falla al pedir credenciales | GitHub no da token OIDC a los forks: es lo esperado |

## Limpiar

Con las credenciales de administrador y las variables del paso 3, primero lo que ha creado Terraform: la EC2 y después los proyectos de
CodeBuild.

```bash
for stack in stacks/app platform/runner; do
  terraform -chdir="$stack" init -backend-config="$PWD/accounts/dev.s3.tfbackend"
  terraform -chdir="$stack" destroy -var-file="$PWD/accounts/dev.tfvars"
done

aws cloudformation delete-stack --stack-name terraform-baseline
aws cloudformation wait stack-delete-complete --stack-name terraform-baseline
```

El bucket `tfstate-<cuenta>-<región>` se conserva a propósito para no perder el state. Para borrarlo, en la consola de S3 elígelo, pulsa
*Empty* y luego *Delete*. Si quieres, borra también el repositorio: `gh repo delete ORG/REPO`.
