# Desplegar Terraform con GitHub desde cada cuenta AWS

Fecha: 17 de diciembre de 2026. Alcance: de 1 a 5 cuentas en AWS Organizations, con VPC que ya tienen
salida a Internet (NAT o salida central). Precios de eu-west-1, sin IVA y sin descontar capas gratuitas.

**Cómo leerlo:** el [apartado 3](#3-base-común-lo-que-tiene-que-existir-antes) se monta siempre. Después se
elige una opción del [apartado 4](#4-opciones-principales); las del [apartado 7](#7-otras-alternativas) son
para casos particulares. Cada una trae su configuración mínima.

## 1. Recomendación

**GitHub lanza todos los despliegues. Los que necesitan red privada se ejecutan en un proyecto de CodeBuild
dentro de la VPC de cada cuenta, y ese proyecto también lo crea Terraform.**

- **Nada se aplica sin aprobación, en ninguna cuenta.** Cada despliegue calcula el plan, se detiene y, cuando alguien lo aprueba, aplica
  exactamente ese plan ([apartado 3.4](#34-aprobación-obligatoria-en-cada-apply)).
- **El pipeline deja de necesitar VPN.** El build nace dentro de la red de la cuenta.
- **Lo que tiene que existir antes se reduce a tres piezas**: el proveedor OIDC de GitHub, dos roles y un
  bucket de state. Se crean una vez por cuenta. Todo lo demás lo crea Terraform.
- **No hay coste fijo nuevo.** Con la NAT ya pagada, cada cuenta cuesta unos 5–8 USD al mes con 100
  ejecuciones privadas.
- **Lo que solo llama a APIs de AWS se queda en el runner de GitHub**, que es lo más simple y barato.

```mermaid
graph TB
  GH["GitHub Actions<br/>lanza el plan"] --> OK{"Aprobación<br/>de una persona"}
  OK -->|"OIDC, sin claves"| Q{"¿Necesita la red<br/>de la cuenta?"}
  Q -->|"no"| A["A · Terraform en el<br/>runner de GitHub"]
  Q -->|"sí"| B["B · Terraform en CodeBuild,<br/>dentro de la VPC"]
  A --> API["APIs públicas de AWS"]
  B --> API
  B --> PRIV["EKS, RDS, ALB<br/>privados"]
  B --> ONP["On-premises, por la<br/>VPN o TGW de la VPC"]
```

> **Tres condiciones pueden cambiar esta recomendación**
> 1. CodeBuild **no funciona en VPC compartidas por RAM** (*Resource Access Manager*; no es memoria RAM, sino el
>    servicio que comparte de forma segura recursos de AWS entre cuentas, dentro de tu organización o de unidades
>    organizativas). Si tus subredes son de otra cuenta, usa Fargate ([7.2](#72-tarea-de-fargate)) o EC2
>    ([opción E](#e-ec2-con-el-runner-de-github)), que sí las admiten.
> 2. Si un despliegue llega a on-premises, la VPC necesita **ruta hasta allí**. CodeBuild ahorra el cliente
>    VPN, pero no crea esa conexión.
> 3. GitHub solo puede exigir un aprobador en repos públicos o con **GitHub Enterprise**. Si tu repo es privado y
>    tienes Free, Pro o Team, usa la [opción D](#d-codepipeline-con-codebuild), que aprueba en AWS.

## 2. Qué despliegues necesitan red privada

**Las APIs de AWS son públicas**: crear una VPC, un RDS privado o un clúster de EKS no exige estar dentro de la
red. Solo lo exige hablar *con* el recurso ya creado.

| Qué hace el despliegue | Ejemplo | ¿Red privada? | Opción |
|---|---|:--:|---|
| Solo usa el provider `aws` | crear VPC, Lambda, RDS, EKS | No | A |
| Entra en un recurso privado | providers `kubernetes`, `helm`, `postgresql`; `remote-exec` | Sí | B |
| Llama a un sistema on-premises | provider `vault`, módulos en un Git interno | Sí, y ruta a on-premises | B |
| Lo bloquea una política por origen | `aws:SourceIp`, `aws:SourceVpce`, lista de IP de un tercero | Sí | B; sale por la IP fija de la NAT o por el VPC endpoint |

Para clasificar cada stack:

```bash
terraform providers                                   # ¿hay alguno que no sea aws?
grep -rnE 'remote-exec|local-exec|source *= *"git' .  # provisioners y módulos internos
grep -rnE 'aws:Source(Ip|Vpc|Vpce)' .                 # políticas por origen de red
```

Si quedan dudas, lanza el `plan` desde el runner de GitHub. Un **timeout** indica que falta red. Un
**AccessDenied** que no aparece con la VPN indica una política por IP o por endpoint.

Si un stack mezcla ambas cosas, sepáralo en dos: la infraestructura por la opción A, y lo que entra en
recursos privados por la B.

## 3. Base común: lo que tiene que existir antes

Para ejecutar Terraform en una cuenta hacen falta credenciales, un sitio para el state y una máquina. Si todo
eso lo creara el propio Terraform, nada podría arrancar. La salida es ordenarlo en capas, donde **cada capa se lanza
desde fuera de sí misma**:

```mermaid
graph TB
  M["Cuenta de gestión<br/>StackSet"] --> C0["Capa 0 · base<br/>OIDC, roles, bucket de state"]
  G["Runner de GitHub<br/>opción A"] --> C1["Capa 1 · platform/*<br/>entorno de ejecución en la VPC"]
  C0 -->|"credenciales y state"| C1
  C1 -->|"red privada"| C2["Capa 2 · stacks/*<br/>tu infraestructura"]
  C0 -->|"sin red privada"| C2
```

La clave es la capa 1: **crear un proyecto de CodeBuild, un pipeline o una EC2 solo usa APIs públicas de AWS**. Lo
hace el runner de GitHub, sin VPN y sin que exista nada todavía dentro de la VPC.

```text
bootstrap/                    capa 0: account-baseline.yaml y main.tf
platform/<opción>/            capa 1: solo la carpeta de la opción elegida (B, C, D o E)
stacks/<nombre>/              capa 2: tu infraestructura
accounts/<entorno>.tfvars     valores de cada cuenta
accounts/<entorno>.s3.tfbackend
.github/workflows/
```

### 3.1 Capa 0: credenciales y state

Dos roles en lugar de uno. Un pull request puede contener código sin revisar, y `terraform plan` ya ejecuta código:

| Rol | Quién lo asume | Permisos |
|---|---|---|
| `terraform-plan` | pull requests, y el plan previo a cada `apply` | lectura, el lock del state, guardar el plan y lanzar su propio build |
| `terraform-apply` | solo jobs de `main` que hayan pasado la aprobación del environment | despliegue |

<details>
<summary><code>bootstrap/account-baseline.yaml</code> · OIDC, bucket de state y los dos roles</summary>

```yaml
AWSTemplateFormatVersion: '2010-09-09'
Description: Lo minimo para que GitHub pueda lanzar Terraform en una cuenta.

Parameters:
  GitHubSubject: {Type: String, Description: 'Prefijo del claim sub, por ejemplo repo:ORG/REPO'}
  EnvironmentName: {Type: String, Description: 'GitHub environment de la cuenta'}
  ApplyPolicyArn: {Type: String, Default: 'arn:aws:iam::aws:policy/AdministratorAccess'}
  CreateOidcProvider: {Type: String, AllowedValues: ['true', 'false'], Default: 'true'}

Conditions:
  NewOidcProvider: !Equals [!Ref CreateOidcProvider, 'true']

Resources:
  OidcProvider:
    Type: AWS::IAM::OIDCProvider
    Condition: NewOidcProvider
    Properties:
      Url: https://token.actions.githubusercontent.com
      ClientIdList: [sts.amazonaws.com]

  # --- State: privado, versionado y solo por TLS ---
  StateBucket:
    Type: AWS::S3::Bucket
    DeletionPolicy: Retain
    UpdateReplacePolicy: Retain
    Properties:
      BucketName: !Sub tfstate-${AWS::AccountId}-${AWS::Region}
      VersioningConfiguration: {Status: Enabled}
      OwnershipControls: {Rules: [{ObjectOwnership: BucketOwnerEnforced}]}
      PublicAccessBlockConfiguration:
        {BlockPublicAcls: true, BlockPublicPolicy: true, IgnorePublicAcls: true, RestrictPublicBuckets: true}
      LifecycleConfiguration:
        Rules:
          - Id: runs
            Prefix: runs/
            Status: Enabled
            ExpirationInDays: 7
            NoncurrentVersionExpiration: {NoncurrentDays: 1}

  StateBucketPolicy:
    Type: AWS::S3::BucketPolicy
    Properties:
      Bucket: !Ref StateBucket
      PolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Deny
            Principal: '*'
            Action: s3:*
            Resource:
              - !GetAtt StateBucket.Arn
              - !Sub ${StateBucket.Arn}/*
            Condition: {Bool: {aws:SecureTransport: 'false'}}

  # --- terraform-plan: solo lectura, para pull requests y para el plan previo al apply ---
  PlanRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: terraform-plan
      ManagedPolicyArns: [arn:aws:iam::aws:policy/ReadOnlyAccess]
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal:
              Federated: !Sub arn:aws:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com
            Action: sts:AssumeRoleWithWebIdentity
            Condition:
              StringEquals:
                token.actions.githubusercontent.com:aud: sts.amazonaws.com
                token.actions.githubusercontent.com:sub:
                  - !Sub ${GitHubSubject}:pull_request
                  - !Sub ${GitHubSubject}:ref:refs/heads/main
          - Effect: Allow
            Principal: {Service: codebuild.amazonaws.com}
            Action: sts:AssumeRole
            Condition:
              ArnLike:
                aws:SourceArn: !Sub arn:aws:codebuild:*:${AWS::AccountId}:project/terraform-plan
      Policies:
        - PolicyName: state-lock-and-build
          PolicyDocument:
            Version: '2012-10-17'
            Statement:
              - Effect: Allow
                Action: [s3:PutObject, s3:DeleteObject]
                Resource: !Sub ${StateBucket.Arn}/*.tflock
              - Effect: Allow
                Action: s3:PutObject
                Resource: !Sub ${StateBucket.Arn}/runs/plan/*
              # El resto solo hace falta en la opcion B: lanzar el build de plan
              # y correr dentro de la VPC.
              - Effect: Allow
                Action: [codebuild:StartBuild, codebuild:StopBuild]
                Resource: !Sub arn:aws:codebuild:*:${AWS::AccountId}:project/terraform-plan
              - Effect: Allow
                Action: [logs:CreateLogStream, logs:PutLogEvents]
                Resource: !Sub arn:aws:logs:*:${AWS::AccountId}:log-group:/aws/codebuild/terraform-plan*
              - Effect: Allow
                Action: [ec2:CreateNetworkInterface, ec2:DeleteNetworkInterface]
                Resource: '*'
              - Effect: Allow
                Action: ec2:CreateNetworkInterfacePermission
                Resource: !Sub arn:aws:ec2:*:${AWS::AccountId}:network-interface/*
                Condition: {StringEquals: {ec2:AuthorizedService: codebuild.amazonaws.com}}

  # --- terraform-apply: solo desde main y con el environment aprobado ---
  # Con la opcion D, borra la primera entrada de Statement: solo desplegara el pipeline.
  ApplyRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: terraform-apply
      ManagedPolicyArns: [!Ref ApplyPolicyArn]
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal:
              Federated: !Sub arn:aws:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com
            Action: sts:AssumeRoleWithWebIdentity
            Condition:
              StringEquals:
                token.actions.githubusercontent.com:aud: sts.amazonaws.com
                token.actions.githubusercontent.com:sub: !Sub ${GitHubSubject}:environment:${EnvironmentName}
                token.actions.githubusercontent.com:ref: refs/heads/main
          - Effect: Allow
            Principal: {Service: codebuild.amazonaws.com}
            Action: sts:AssumeRole
            Condition:
              ArnLike:
                aws:SourceArn: !Sub arn:aws:codebuild:*:${AWS::AccountId}:project/terraform-apply
      Policies:
        - PolicyName: protect-baseline
          PolicyDocument:
            Version: '2012-10-17'
            Statement:
              - Effect: Deny
                Action:
                  - iam:AddClientID*
                  - iam:Attach*
                  - iam:Delete*
                  - iam:Detach*
                  - iam:Put*
                  - iam:RemoveClientID*
                  - iam:Update*
                Resource:
                  - !Sub arn:aws:iam::${AWS::AccountId}:role/terraform-*
                  - !Sub arn:aws:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com
```

</details>

El valor de `GitHubSubject` se lee, no se escribe a mano: los repositorios creados desde el 15 de julio de 2026 llevan
IDs inmutables dentro.

```bash
gh api repos/ORG/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix   # repo:ORG/REPO, o con IDs
```

**Con una sola cuenta**, o para la cuenta de gestión, basta la CLI con credenciales de administrador:

```bash
aws cloudformation deploy --stack-name terraform-baseline \
  --template-file bootstrap/account-baseline.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides GitHubSubject=repo:ORG/REPO EnvironmentName=dev
```

**Con varias cuentas**, un StackSet las crea todas desde la cuenta de gestión. Las cuentas no necesitan nada previo,
porque CloudFormation guarda su propio estado. Se prepara una vez en toda la organización:

```bash
aws cloudformation activate-organizations-access
aws s3 mb s3://tfstate-bootstrap-999999999999 --region eu-west-1
aws s3api put-bucket-versioning --bucket tfstate-bootstrap-999999999999 \
  --versioning-configuration Status=Enabled
```

`bootstrap/main.tf`:

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    bucket       = "tfstate-bootstrap-999999999999" # cuenta de gestion
    key          = "bootstrap.tfstate"
    region       = "eu-west-1"
    use_lockfile = true
  }
}

provider "aws" {
  region              = "eu-west-1"
  allowed_account_ids = ["999999999999"]
}

locals {
  ou_id = "ou-abcd-11111111" # OU que contiene las cuentas
  accounts = {
    "111111111111" = { environment = "dev", create_oidc = true }
    "222222222222" = { environment = "prod", create_oidc = true }
  }
}

resource "aws_cloudformation_stack_set" "baseline" {
  name             = "terraform-baseline"
  permission_model = "SERVICE_MANAGED"
  capabilities     = ["CAPABILITY_NAMED_IAM"]
  template_body    = file("account-baseline.yaml")

  parameters = {
    GitHubSubject   = "repo:ORG/REPO" # el valor que devolvio gh api
    EnvironmentName = "none"
  }

  auto_deployment {
    enabled = false
  }
  managed_execution {
    active = true # encola las cuentas en vez de fallar si coinciden dos
  }

  lifecycle {
    ignore_changes = [administration_role_arn]
  }
}

resource "aws_cloudformation_stack_set_instance" "account" {
  for_each       = local.accounts
  stack_set_name = aws_cloudformation_stack_set.baseline.name

  deployment_targets {
    organizational_unit_ids = [local.ou_id]
    account_filter_type     = "INTERSECTION"
    accounts                = [each.key]
  }

  parameter_overrides = {
    EnvironmentName    = each.value.environment
    CreateOidcProvider = tostring(each.value.create_oidc)
  }
}
```

Se lanza a mano, con credenciales de administrador de la cuenta de gestión. Se repite solo para añadir una cuenta o cambiar la
base:

```bash
cd bootstrap && terraform init && terraform apply
```

Los StackSets de este tipo no despliegan en la propia cuenta de gestión. AWS recomienda usarla lo menos posible: cuando
esto funcione, delega StackSets en otra cuenta y añade `call_as = "DELEGATED_ADMIN"` a los dos recursos.

### 3.2 Valores de cada cuenta

`accounts/dev.tfvars` y `accounts/dev.s3.tfbackend`; para prod, otros dos con sus valores:

```hcl
account_id         = "111111111111"
region             = "eu-west-1"
environment        = "dev"
vpc_id             = "vpc-0123456789abcdef0"
private_subnet_ids = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
```

```hcl
bucket = "tfstate-111111111111-eu-west-1"
region = "eu-west-1"
```

Un stack puede recibir variables que no declara: Terraform solo muestra un aviso.

### 3.3 Cabecera de cada stack

`stacks/app/main.tf`. Las carpetas `platform/*` llevan la misma, con su propio `key` y las variables `vpc_id` (string) y
`private_subnet_ids` (list(string)):

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "app.tfstate" # uno distinto por stack
    encrypt      = true
    use_lockfile = true
  }
}

variable "account_id" { type = string }
variable "region" { type = string }
variable "environment" { type = string }

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id] # se niega a tocar otra cuenta
  default_tags { tags = { Environment = var.environment, ManagedBy = "terraform" } }
}

# ...tus recursos
```

Guarda en git el fichero `.terraform.lock.hcl` de cada stack: así todas las ejecuciones usan el mismo provider.

### 3.4 Aprobación obligatoria en cada apply

```mermaid
graph TB
  PR["Pull request<br/>plan informativo"] --> M["Merge a main"]
  M --> P["Plan de dev<br/>se guarda con su huella"]
  P --> A1{"Aprobación<br/>dev"}
  A1 -->|"sí"| D["apply de ese<br/>mismo plan en dev"]
  A1 -->|"no"| X["No se aplica nada"]
  D --> P2["Plan de prod"]
  P2 --> A2{"Aprobación<br/>prod"}
  A2 -->|"sí"| D2["apply de ese<br/>mismo plan en prod"]
  A2 -->|"no"| X
```

- **Se aprueba un plan concreto.** El `apply` usa el fichero guardado, no calcula otro. Antes comprueba su huella SHA-256, por si
  alguien lo hubiera cambiado.
- **Un plan viejo no sirve.** Si el state ha cambiado desde que se calculó, Terraform lo rechaza y hay que relanzar. A los 7 días, el
  plan guardado se borra.
- **No depende solo del workflow.** `terraform-apply` únicamente confía en jobs con el environment de esa cuenta. Un workflow que quite
  la línea `environment` no consigue credenciales.

**Dónde se aprueba depende del repositorio:**

| Repositorio | ¿Puede GitHub exigir un aprobador? | Qué usar |
|---|:--:|---|
| Público, con cualquier plan | sí | A o B con [environments](#configurar-la-aprobación-en-github); C y E no son para repos públicos |
| Privado con Enterprise | sí | A, B, C o E con environments |
| Privado con Free, Pro o Team | **no** | [opción D](#d-codepipeline-con-codebuild) para todos los stacks, también los que no necesitan red privada; o [HCP Terraform](#79-hcp-terraform-con-agentes) si ya lo usas |

#### B o C con un repo privado con Enterprise

Enterprise no inclina la balanza: la aprobación obligatoria funciona igual en las dos, con el mismo `environment` en el job `apply`. Lo
que sigue distinguiéndolas:

| | B · GitHub lanza CodeBuild | C · CodeBuild como runner |
|---|---|---|
| Workflows | más complejos: empaqueta el código, lo sube a S3 y lanza el build | los de la opción A; solo cambia `runs-on` |
| Qué corre en la VPC | solo el buildspec fijo de los dos proyectos | cualquier step de cualquier job que pida la etiqueta, también de una rama de PR |
| Integración entre AWS y GitHub | ninguna: GitHub llama a AWS con OIDC | conexión de CodeConnections, GitHub App y webhook |
| Logs | los copia la action desde CodeBuild | nativos en el job |
| Minutos de GitHub | el job espera mientras corre el build y los consume | no consume: el job corre en CodeBuild |
| Riesgo de precio | ninguno | el cargo aplazado a los runners self-hosted ([apartado 5](#5-costes)) |

- **Si en la VPC solo se ejecuta Terraform, B.** Hay menos superficie: ni GitHub App instalada ni webhook, y un PR no puede meter steps
  propios dentro de la VPC.
- **Si en la VPC hacen falta más cosas, C.** Tests de integración, `kubectl`, migraciones o varios steps encadenados se escriben como
  workflows normales; en B habría que meterlos en buildspecs.
- **La ventaja de B es menor de lo que parece.** En B, el plan de un PR también ejecuta en la VPC el código Terraform del PR, y Terraform
  puede lanzar comandos, por ejemplo con el data source `external`. En C basta con editar el workflow; en B hay que esconderlo en el
  Terraform. En las dos, limita quién puede abrir PRs que se planifican dentro de la VPC.

Lanzar el `apply` a mano con `workflow_dispatch` no sustituye a la aprobación: lo puede hacer cualquiera con permiso de escritura, y AWS no
distingue quién lo revisó.

#### Configurar la aprobación en GitHub

Un environment por cuenta, **todos con aprobador, también dev**, y con el mismo nombre que en `EnvironmentName`. Primero se protege
`main`: si el repositorio no tiene ninguna rama protegida, GitHub deja desplegar desde cualquiera.

```bash
gh api -X PUT repos/ORG/REPO/branches/main/protection --input - <<'JSON'
{
  "required_pull_request_reviews": {"required_approving_review_count": 1},
  "enforce_admins": true, "required_status_checks": null, "restrictions": null
}
JSON

for env in dev prod; do
  gh api -X PUT "repos/ORG/REPO/environments/$env" --input - <<'JSON'
{
  "reviewers": [{"type": "User", "id": 1234567}, {"type": "Team", "id": 7654321}],
  "prevent_self_review": true,
  "deployment_branch_policy": {"protected_branches": true, "custom_branch_policies": false}
}
JSON
done
```

- Los `id` salen de `gh api users/LOGIN --jq .id` y `gh api orgs/ORG/teams/EQUIPO --jq .id`. Basta con que apruebe uno de la lista.
- `prevent_self_review` impide que apruebe quien lanzó el despliegue. Si trabajas solo, ponlo a `false`, o nadie podrá aprobar.
- **Desmarca a mano** *Allow administrators to bypass configured protection rules* en *Settings → Environments*, en cada uno. Viene
  activado y deja que un administrador se salte la aprobación.

Para aprobar: abre la ejecución en *Actions*, lee la salida del job `plan` y pulsa *Review deployments*.

**Qué no cubre:** la aprobación protege el pipeline, no la cuenta. Un administrador de AWS puede seguir cambiando recursos o lanzando el build
`terraform-apply` por su cuenta. Limita esos permisos con Identity Center y SCP.

### 3.5 Si algo falla o ya existía

| Situación | Qué hacer |
|---|---|
| Alguien borró o cambió el entorno de la capa 1 | relanzar el workflow `platform`: lo recrea o lo corrige |
| Alguien cambió un rol de la base o el OIDC | `aws cloudformation detect-stack-drift` en esa cuenta enseña qué cambió; lo corrige un administrador, no el pipeline |
| La cuenta ya tenía el proveedor OIDC de GitHub (solo cabe uno por URL) | `create_oidc = false` para esa cuenta; comprueba que admite la audiencia `sts.amazonaws.com` |
| Ya hay un recurso con el mismo nombre | un bloque `import` en ese stack |
| Hay mucha infraestructura creada a mano | `terraform query` con `-generate-config-out` la localiza y escribe los `import` |

## 4. Opciones principales

| | Opción | Red privada | Dónde se aprueba | Paso manual por cuenta | USD al mes por cuenta* | Encaja si… |
|---|---|:--:|---|---|--:|---|
| **A** | Runner de GitHub [link](https://github.com/VanGoMu/terraform-github-runner) | no | GitHub | ninguno | 0–3 | el stack solo usa APIs de AWS |
| **B** | **GitHub lanza CodeBuild** (recomendada) [link](https://github.com/VanGoMu/terraform-codebuild-wf-dispatch) | sí | GitHub | ninguno | 5–8 | quieres que todo lo cree Terraform |
| **C** | CodeBuild como runner de GitHub [link](https://github.com/VanGoMu/terraform-codebuild-runner-deploy) | sí | GitHub | autorizar la conexión | 5 | repo privado y workflows que usan *actions* |
| **D** | CodePipeline + CodeBuild [link](https://github.com/VanGoMu/terraform-codepipeline-codebuild) | sí | **AWS** | autorizar la conexión | 6 | GitHub no puede exigir aprobador |
| **E** | EC2 con el runner | sí | GitHub | registrar el runner | 18 | VPC compartida, o jobs largos y muy frecuentes |

\* 100 ejecuciones de 5 minutos; cálculo en el [apartado 5](#5-costes).

**Orden en todas:** capa 0 → conexión con GitHub (solo C y D) → workflow `platform` (B, C, D y E) → tus stacks.
Mientras un despliegue espera la aprobación no se paga nada, ni en GitHub ni en AWS.

### A. Runner de GitHub

```mermaid
graph LR
  J["Job en<br/>ubuntu-24.04"] -->|"token OIDC"| STS["STS"]
  STS -->|"credenciales de 1 h"| J
  J -->|"terraform"| API["APIs de AWS"]
  J -.->|"no llega"| P["Recursos privados"]
```

Despliegue de una cuenta, desde el merge:

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub Actions
  participant I as IAM (OIDC)
  participant S as Bucket S3
  participant A as APIs de AWS
  P->>G: merge a main
  Note over G: job plan
  G->>I: pide el rol terraform-plan
  I-->>G: credenciales de solo lectura
  G->>A: terraform plan
  G->>S: guarda tfplan
  Note over G: anota la huella SHA-256
  G-->>P: pide aprobación
  Note over P,G: en espera, sin runner encendido
  alt aprueba
    P->>G: Approve and deploy
    Note over G: job apply
    G->>I: pide el rol terraform-apply
    I-->>G: credenciales de despliegue
    S->>G: descarga tfplan
    Note over G: comprueba la huella
    G->>A: terraform apply tfplan
    G-->>P: resultado
  else rechaza
    P->>G: Reject
    Note over G: termina sin aplicar nada
  end
```

Un workflow reutilizable hace el trabajo, y cada stack solo lo llama. `.github/workflows/terraform.yml`:

```yaml
name: terraform

on:
  workflow_call:
    inputs:
      stack: {type: string, required: true}
      env: {type: string, required: true}
      account: {type: string, required: true}
      runner: {type: string, default: ubuntu-24.04}

env:
  AWS_REGION: eu-west-1
  BUCKET: tfstate-${{ inputs.account }}-eu-west-1
  STACK: ${{ inputs.stack }}

jobs:
  plan:
    runs-on: ${{ inputs.runner }}
    outputs:
      key: ${{ steps.save.outputs.key }}
      sha256: ${{ steps.save.outputs.sha256 }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with: {terraform_version: 1.17.3, terraform_wrapper: false}
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: arn:aws:iam::${{ inputs.account }}:role/terraform-plan
          aws-region: ${{ env.AWS_REGION }}
      - run: terraform -chdir="$STACK" init -backend-config="$PWD/accounts/${{ inputs.env }}.s3.tfbackend"
      - run: >-
          terraform -chdir="$STACK" plan -input=false -lock-timeout=5m -out=tfplan
          -var-file="$PWD/accounts/${{ inputs.env }}.tfvars"
      # Guarda el plan que se va a aprobar, y su huella.
      - id: save
        if: github.event_name != 'pull_request'
        run: |
          key="runs/plan/$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT.tfplan"
          aws s3 cp "$STACK/tfplan" "s3://$BUCKET/$key"
          echo "key=$key" >> "$GITHUB_OUTPUT"
          echo "sha256=$(sha256sum "$STACK/tfplan" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"

  apply:
    needs: plan
    if: github.event_name != 'pull_request'
    runs-on: ${{ inputs.runner }}
    environment: ${{ inputs.env }} # se detiene aqui hasta que alguien aprueba
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with: {terraform_version: 1.17.3, terraform_wrapper: false}
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: arn:aws:iam::${{ inputs.account }}:role/terraform-apply
          aws-region: ${{ env.AWS_REGION }}
      - run: terraform -chdir="$STACK" init -backend-config="$PWD/accounts/${{ inputs.env }}.s3.tfbackend"
      # Aplica ese mismo plan: si alguien lo ha cambiado, la huella no coincide y falla.
      - env:
          KEY: ${{ needs.plan.outputs.key }}
          SHA256: ${{ needs.plan.outputs.sha256 }}
        run: |
          aws s3 cp "s3://$BUCKET/$KEY" "$STACK/tfplan"
          echo "$SHA256  $STACK/tfplan" | sha256sum --check
          terraform -chdir="$STACK" apply -input=false -lock-timeout=5m tfplan
```

`.github/workflows/app.yml`, uno por stack:

```yaml
name: app

on:
  pull_request:
    paths: [stacks/app/**, accounts/**]
  push:
    branches: [main]
    paths: [stacks/app/**, accounts/**]
  workflow_dispatch: # para relanzarlo a mano; tambien pide aprobacion

permissions:
  contents: read
  id-token: write

jobs:
  app:
    strategy:
      max-parallel: 1 # prod no empieza hasta que dev esta aprobado y aplicado
      matrix:
        include:
          - {env: dev, account: '111111111111'}
          - {env: prod, account: '222222222222'}
    uses: ./.github/workflows/terraform.yml
    with:
      stack: stacks/app
      env: ${{ matrix.env }}
      account: ${{ matrix.account }}
```

En un pull request solo corre `plan`. En `main`, `apply` espera la aprobación de cada cuenta, una detrás de otra. Si se rechaza dev, prod ni
siquiera empieza.

Una cuenta nueva es una línea en `matrix` y sus dos ficheros en `accounts/`. Los ID de cuenta no son secretos. En un repo público,
la salida del `plan` la ve cualquiera, y los pull requests desde un fork fallan porque GitHub no les da token OIDC.

**`platform.yml`, para las opciones B a E**, es una copia de `app.yml` con otro `name` y con `stacks/app` cambiado por la carpeta de la
opción: `platform/runner` (B), `platform/github-runner` (C), `platform/pipeline` (D) o `platform/ec2-runner` (E). También pide aprobación.

### B. GitHub lanza CodeBuild (recomendada)

```mermaid
graph TB
  subgraph G["GitHub"]
    J["Job plan o apply"]
  end
  subgraph C["Cuenta AWS"]
    S3["Bucket<br/>código y state"]
    subgraph V["VPC, subred privada"]
      CB["CodeBuild<br/>terraform"] --> R["Recurso privado"]
    end
  end
  J -->|"1 · sube el zip"| S3
  J -->|"2 · StartBuild"| CB
  S3 <-->|"código y plan"| CB
  CB -->|"3 · logs y resultado"| J
```

Despliegue de una cuenta, desde el merge. GitHub obtiene las credenciales igual que en A:

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub Actions
  participant S as Bucket S3
  participant C as CodeBuild en la VPC
  participant R as Recurso privado
  P->>G: merge a main
  Note over G: job plan, rol terraform-plan
  G->>S: sube el código
  G->>C: StartBuild terraform-plan
  S->>C: descarga el código
  C->>R: terraform plan
  C->>S: guarda plan.zip (código y tfplan)
  C-->>G: logs y resultado
  Note over G: anota la huella SHA-256
  G-->>P: pide aprobación
  Note over P,C: en espera, sin nada encendido
  alt aprueba
    P->>G: Approve and deploy
    Note over G: job apply, rol terraform-apply
    S->>G: descarga plan.zip
    Note over G: comprueba la huella
    G->>S: lo copia a runs/apply
    G->>C: StartBuild terraform-apply
    S->>C: descarga plan.zip
    C->>R: terraform apply tfplan
    C-->>G: logs y resultado
  else rechaza
    P->>G: Reject
    Note over G: termina sin aplicar nada
  end
```

- **A favor:** sin webhook, sin token y sin conexión que autorizar. GitHub no registra ningún runner, así que sirve también
  con repos públicos.
- **En contra:** dentro del build corren comandos, no *actions*. En repos privados se paga el minuto de GitHub que
  espera.

`platform/runner/main.tf`, debajo de la cabecera de 3.3:

```hcl
locals {
  commands = {
    plan  = "plan -input=false -lock-timeout=5m -out=tfplan -var-file=\"$PWD/accounts/$TF_ENV.tfvars\""
    apply = "apply -input=false -lock-timeout=5m tfplan" # solo el plan ya aprobado
  }
}

# Es lo que se autoriza en el recurso privado (RDS, EKS) o en el firewall.
resource "aws_security_group" "runner" {
  name        = "terraform-runner"
  description = "Terraform runner, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_cloudwatch_log_group" "runner" {
  for_each          = local.commands
  name              = "/aws/codebuild/terraform-${each.key}"
  retention_in_days = 30
}

# Dos proyectos, terraform-plan y terraform-apply, cada uno con el rol del mismo nombre.
resource "aws_codebuild_project" "runner" {
  for_each      = local.commands
  name          = "terraform-${each.key}"
  service_role  = "arn:aws:iam::${var.account_id}:role/terraform-${each.key}"
  build_timeout = 60
  depends_on    = [aws_cloudwatch_log_group.runner]

  source {
    type = "NO_SOURCE" # el codigo lo aporta cada ejecucion
    buildspec = yamlencode({
      version = 0.2
      phases = { build = { commands = [
        "terraform -chdir=\"$STACK\" init -backend-config=\"$PWD/accounts/$TF_ENV.s3.tfbackend\"",
        "terraform -chdir=\"$STACK\" ${each.value}",
      ] } }
      artifacts = { files = ["**/*"], exclude-paths = ["**/.terraform/**/*"] }
    })
  }

  # plan guarda el codigo y el plan en runs/plan/<id del build>/plan.zip; apply no guarda nada.
  artifacts {
    type           = each.key == "plan" ? "S3" : "NO_ARTIFACTS"
    location       = each.key == "plan" ? "tfstate-${var.account_id}-${var.region}" : null
    path           = each.key == "plan" ? "runs/plan" : null
    namespace_type = each.key == "plan" ? "BUILD_ID" : null
    name           = each.key == "plan" ? "plan.zip" : null
    packaging      = each.key == "plan" ? "ZIP" : null
  }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "public.ecr.aws/hashicorp/terraform:1.17.3"
  }

  vpc_config {
    vpc_id             = var.vpc_id
    subnets            = var.private_subnet_ids
    security_group_ids = [aws_security_group.runner.id]
  }
}
```

`.github/workflows/terraform-private.yml`. Es el equivalente de `terraform.yml`, con los dos pasos de Terraform dentro de CodeBuild:

```yaml
name: terraform-private

on:
  workflow_call:
    inputs:
      stack: {type: string, required: true}
      env: {type: string, required: true}
      account: {type: string, required: true}

env:
  AWS_REGION: eu-west-1
  BUCKET: tfstate-${{ inputs.account }}-eu-west-1
  STACK: ${{ inputs.stack }}
  TF_ENV: ${{ inputs.env }}
  RUN: ${{ github.run_id }}-${{ github.run_attempt }}

jobs:
  plan:
    runs-on: ubuntu-24.04
    outputs:
      key: ${{ steps.save.outputs.key }}
      sha256: ${{ steps.save.outputs.sha256 }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: arn:aws:iam::${{ inputs.account }}:role/terraform-plan
          aws-region: ${{ env.AWS_REGION }}
      - run: git archive --format=zip -o source.zip HEAD && aws s3 cp source.zip "s3://$BUCKET/runs/plan/$RUN.zip"
      - id: build
        uses: aws-actions/aws-codebuild-run-build@7e46c3fa1c1f217e26a73712796b1f78938b534b # v1.0.19
        with:
          project-name: terraform-plan
          source-type-override: S3
          source-location-override: ${{ env.BUCKET }}/runs/plan/${{ env.RUN }}.zip
          env-vars-for-codebuild: STACK, TF_ENV
      # CodeBuild ha dejado en S3 un zip con el codigo y el plan. Anota cual es, y su huella.
      - id: save
        if: github.event_name != 'pull_request'
        env:
          BUILD_ID: ${{ steps.build.outputs.aws-build-id }}
        run: |
          key="runs/plan/${BUILD_ID#*:}/plan.zip"
          aws s3 cp "s3://$BUCKET/$key" plan.zip
          echo "key=$key" >> "$GITHUB_OUTPUT"
          echo "sha256=$(sha256sum plan.zip | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"

  apply:
    needs: plan
    if: github.event_name != 'pull_request'
    runs-on: ubuntu-24.04
    environment: ${{ inputs.env }} # se detiene aqui hasta que alguien aprueba
    steps:
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: arn:aws:iam::${{ inputs.account }}:role/terraform-apply
          aws-region: ${{ env.AWS_REGION }}
      # Comprueba la huella y lo copia donde un pull request no puede escribir.
      - env:
          KEY: ${{ needs.plan.outputs.key }}
          SHA256: ${{ needs.plan.outputs.sha256 }}
        run: |
          aws s3 cp "s3://$BUCKET/$KEY" plan.zip
          echo "$SHA256  plan.zip" | sha256sum --check
          aws s3 cp plan.zip "s3://$BUCKET/runs/apply/$RUN.zip"
      - uses: aws-actions/aws-codebuild-run-build@7e46c3fa1c1f217e26a73712796b1f78938b534b # v1.0.19
        with:
          project-name: terraform-apply
          source-type-override: S3
          source-location-override: ${{ env.BUCKET }}/runs/apply/${{ env.RUN }}.zip
          env-vars-for-codebuild: STACK, TF_ENV
```

El stack lo llama igual que en la opción A, con `uses: ./.github/workflows/terraform-private.yml`.

**Para que llegue al destino**, el recurso privado debe admitir el security group `terraform-runner`. En repos públicos, añade
`hide-cloudwatch-logs: true` a la action, o el plan quedará a la vista de cualquiera. Quien aprueba lo lee entonces en CloudWatch Logs.

**Si el destino es EKS**, los dos roles necesitan además un *access entry* (está en
[7.13](#713-endpoint-público-protegido-por-iam)). La imagen de Terraform no trae AWS CLI, así que la autenticación con
`aws eks get-token` no funciona. Este recurso efímero la sustituye y no deja el token en el state:

```hcl
data "aws_eks_cluster" "this" { name = "app-dev" }

ephemeral "aws_eks_cluster_auth" "this" { name = data.aws_eks_cluster.this.name }

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  token                  = ephemeral.aws_eks_cluster_auth.this.token
}
```

### C. CodeBuild como runner de GitHub

```mermaid
graph TB
  W["Workflow<br/>runs-on: codebuild-…"] -->|"webhook<br/>WORKFLOW_JOB_QUEUED"| CB["CodeBuild en la VPC<br/>un runner por job"]
  CN["Conexión con GitHub<br/>CodeConnections"] --- CB
  CB -->|"ejecuta los steps"| W
  CB --> R["Recurso privado"]
```

Despliegue de una cuenta, desde el merge. CodeBuild arranca dos veces, una por job:

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub
  participant C as CodeBuild en la VPC
  participant S as Bucket S3
  participant R as Recurso privado
  P->>G: merge a main
  G->>C: webhook, job plan en cola
  Note over C: arranca el primer runner
  C->>G: recoge el job plan
  Note over C: asume terraform-plan por OIDC
  C->>R: terraform plan
  C->>S: guarda tfplan
  C-->>G: logs y huella SHA-256
  Note over C: el runner se apaga
  G-->>P: pide aprobación
  Note over P,C: en espera, sin nada encendido
  alt aprueba
    P->>G: Approve and deploy
    G->>C: webhook, job apply en cola
    Note over C: arranca otro runner
    C->>G: recoge el job apply
    Note over C: asume terraform-apply por OIDC
    S->>C: descarga tfplan
    Note over C: comprueba la huella
    C->>R: terraform apply tfplan
    C-->>G: logs y resultado
  else rechaza
    P->>G: Reject
    Note over G: termina sin aplicar nada
  end
```

- **A favor:** las *actions* funcionan igual, y cada job estrena máquina.
- **En contra:** solo para repos privados, porque el pull request de un desconocido podría ejecutar código en tu VPC. Y si el
  proyecto no existe, el job **se queda en cola sin error claro**.
- **Frente a B:** con un repo privado con Enterprise, las dos aprueban igual. Cuándo conviene cada una está en
  [B o C con un repo privado con Enterprise](#b-o-c-con-un-repo-privado-con-enterprise).

Primero, la conexión. Nace en estado `PENDING` y alguien la autoriza en la consola (*Developer Tools → Connections*),
instalando la GitHub App:

```bash
aws codeconnections create-connection --provider-type GitHub --connection-name github
```

Añade a `accounts/dev.tfvars` las variables `repository_url` y `connection_arn`. `platform/github-runner/main.tf`, debajo de la
cabecera de 3.3:

<details>
<summary><code>platform/github-runner/main.tf</code> · rol, conexión, proyecto y webhook</summary>

```hcl
variable "repository_url" { type = string } # https://github.com/ORG/REPO.git
variable "connection_arn" { type = string } # conexion ya autorizada

locals { name = "runner-${var.environment}" } # distinto en cada cuenta: es la etiqueta de runs-on

resource "aws_security_group" "runner" {
  name        = local.name
  description = "GitHub runner, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# El runner no tiene permisos de despliegue: cada job asume terraform-plan o terraform-apply.
resource "aws_iam_role" "runner" {
  name = local.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = var.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "runner" {
  role = aws_iam_role.runner.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.runner.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["codeconnections:GetConnection", "codeconnections:GetConnectionToken"]
        Resource = var.connection_arn
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface", "ec2:DescribeDhcpOptions",
          "ec2:DescribeNetworkInterfaces", "ec2:DescribeSecurityGroups", "ec2:DescribeSubnets", "ec2:DescribeVpcs",
        ]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateNetworkInterfacePermission"
        Resource  = "arn:aws:ec2:${var.region}:${var.account_id}:network-interface/*"
        Condition = { StringEquals = { "ec2:AuthorizedService" = "codebuild.amazonaws.com" } }
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "runner" {
  name              = "/aws/codebuild/${local.name}"
  retention_in_days = 30
}

# Una por cuenta y region: sustituye a la que hubiera.
resource "aws_codebuild_source_credential" "github" {
  auth_type   = "CODECONNECTIONS"
  server_type = "GITHUB"
  token       = var.connection_arn
}

resource "aws_codebuild_project" "runner" {
  name         = local.name
  service_role = aws_iam_role.runner.arn
  depends_on   = [aws_iam_role_policy.runner, aws_codebuild_source_credential.github]

  source {
    type     = "GITHUB"
    location = var.repository_url
  }

  artifacts { type = "NO_ARTIFACTS" }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
  }

  vpc_config {
    vpc_id             = var.vpc_id
    subnets            = var.private_subnet_ids
    security_group_ids = [aws_security_group.runner.id]
  }
}

resource "aws_codebuild_webhook" "runner" {
  project_name = aws_codebuild_project.runner.name
  filter_group {
    filter {
      type    = "EVENT"
      pattern = "WORKFLOW_JOB_QUEUED"
    }
  }
}
```

</details>

Los workflows son los de la opción A. En `app.yml` se añade una línea a `with`:

```yaml
      runner: codebuild-runner-${{ matrix.env }}-${{ github.run_id }}-${{ github.run_attempt }}
```

### D. CodePipeline con CodeBuild

```mermaid
graph LR
  GH["Push a main<br/>en GitHub"] -->|"CodeConnections"| S["Source"]
  S --> P["CodeBuild<br/>plan"]
  P -->|"tfplan"| M{"Aprobación<br/>manual en AWS"}
  M --> A["CodeBuild<br/>apply del tfplan"]
```

Despliegue de una cuenta, desde el merge. GitHub solo avisa del cambio; la aprobación se da en AWS:

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub
  participant L as CodePipeline
  participant C as CodeBuild en la VPC
  participant R as Recurso privado
  P->>G: merge a main
  G->>L: aviso por CodeConnections
  L->>G: descarga el código
  L->>C: paso Plan, rol pipeline-plan
  C->>R: terraform plan
  C-->>L: artefacto con código y tfplan
  L-->>P: paso Approve, pendiente
  Note over P,L: hasta 7 días en espera, sin nada encendido
  alt aprueba
    P->>L: Approve, con permiso de IAM
    L->>C: paso Apply, rol terraform-apply
    C->>R: terraform apply tfplan
    C-->>L: resultado
  else rechaza o no responde
    Note over L: la ejecución falla sin aplicar nada
  end
```

Es la lectura literal de «lanzar desde cada cuenta»: GitHub guarda el código y lo demás ocurre en AWS.

- **A favor:** la aprobación es obligatoria con **cualquier plan de GitHub**, es gratis y se controla con IAM.
- **En contra:** hay un pipeline por stack y cuenta, y el resultado no se ve en el pull request.

Necesita la conexión de la opción C. Añade a `accounts/dev.tfvars` las variables `repository`, `connection_arn` y `stacks`.

<details>
<summary><code>platform/pipeline/main.tf</code> · roles, proyectos y un pipeline por stack</summary>

```hcl
variable "repository" { type = string }     # ORG/REPO
variable "connection_arn" { type = string } # conexion ya autorizada
variable "stacks" { type = set(string) }    # ["stacks/app"]: un pipeline por stack

resource "aws_security_group" "runner" {
  name        = "terraform-pipeline"
  description = "Terraform pipeline, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = "pipeline-${var.account_id}-${var.region}"
  force_destroy = true
}

locals {
  builds = {
    pipeline-plan   = "plan -input=false -lock-timeout=5m -out=tfplan -var-file=\"$PWD/accounts/${var.environment}.tfvars\""
    terraform-apply = "apply -input=false -lock-timeout=5m tfplan" # solo el plan ya aprobado
  }
}

# El plan corre antes de la aprobacion: rol propio, de solo lectura e inaccesible desde GitHub.
resource "aws_iam_role" "plan" {
  name = "pipeline-plan"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { ArnLike = { "aws:SourceArn" = "arn:aws:codebuild:*:${var.account_id}:project/pipeline-plan" } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "plan" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan" {
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::tfstate-${var.account_id}-${var.region}/*.tflock"
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.artifacts.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.terraform["pipeline-plan"].arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface"]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateNetworkInterfacePermission"
        Resource  = "arn:aws:ec2:${var.region}:${var.account_id}:network-interface/*"
        Condition = { StringEquals = { "ec2:AuthorizedService" = "codebuild.amazonaws.com" } }
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "terraform" {
  for_each          = local.builds
  name              = "/aws/codebuild/${each.key}"
  retention_in_days = 30
}

# Dos proyectos, pipeline-plan y terraform-apply, cada uno con el rol del mismo nombre.
resource "aws_codebuild_project" "terraform" {
  for_each     = local.builds
  name         = each.key
  service_role = "arn:aws:iam::${var.account_id}:role/${each.key}"
  depends_on   = [aws_iam_role_policy.plan, aws_iam_role_policy_attachment.plan]

  source {
    type = "CODEPIPELINE"
    buildspec = yamlencode({
      version = 0.2
      phases = { build = { commands = [
        "terraform -chdir=\"$STACK\" init -backend-config=\"$PWD/accounts/${var.environment}.s3.tfbackend\"",
        "terraform -chdir=\"$STACK\" ${each.value}",
      ] } }
      artifacts = { files = ["**/*"], exclude-paths = ["**/.terraform/**/*"] }
    })
  }

  artifacts { type = "CODEPIPELINE" }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "public.ecr.aws/hashicorp/terraform:1.17.3"
  }

  vpc_config {
    vpc_id             = var.vpc_id
    subnets            = var.private_subnet_ids
    security_group_ids = [aws_security_group.runner.id]
  }
}

resource "aws_iam_role" "pipeline" {
  name = "codepipeline-terraform"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codepipeline.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = var.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "pipeline" {
  role = aws_iam_role.pipeline.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
        Resource = var.connection_arn
      },
      {
        Effect   = "Allow"
        Action   = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
        Resource = [for p in aws_codebuild_project.terraform : p.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject*", "s3:PutObject*", "s3:GetBucket*"]
        Resource = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
      },
    ]
  })
}

resource "aws_codepipeline" "terraform" {
  for_each      = var.stacks
  name          = replace(each.value, "/", "-")
  role_arn      = aws_iam_role.pipeline.arn
  pipeline_type = "V2"
  depends_on    = [aws_iam_role_policy.pipeline, aws_codebuild_project.terraform]

  artifact_store {
    type     = "S3"
    location = aws_s3_bucket.artifacts.bucket
  }

  # Solo arranca si cambia este stack o los valores de las cuentas.
  trigger {
    provider_type = "CodeStarSourceConnection"
    git_configuration {
      source_action_name = "GitHub"
      push {
        branches { includes = ["main"] }
        file_paths { includes = ["${each.value}/**", "accounts/**"] }
      }
    }
  }

  stage {
    name = "Source"
    action {
      name             = "GitHub"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeStarSourceConnection"
      version          = "1"
      output_artifacts = ["source"]
      configuration    = { ConnectionArn = var.connection_arn, FullRepositoryId = var.repository, BranchName = "main" }
    }
  }

  stage {
    name = "Plan"
    action {
      name             = "Plan"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      version          = "1"
      input_artifacts  = ["source"]
      output_artifacts = ["plan"]
      configuration = {
        ProjectName          = "pipeline-plan"
        EnvironmentVariables = jsonencode([{ name = "STACK", value = each.value }])
      }
    }
  }

  # Nada se aplica hasta que alguien aprueba aqui, en todas las cuentas.
  stage {
    name = "Approve"
    action {
      name     = "Approve"
      category = "Approval"
      owner    = "AWS"
      provider = "Manual"
      version  = "1"
    }
  }

  stage {
    name = "Apply"
    action {
      name            = "Apply"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["plan"] # aplica exactamente el plan aprobado
      configuration = {
        ProjectName          = "terraform-apply"
        EnvironmentVariables = jsonencode([{ name = "STACK", value = each.value }])
      }
    }
  }
}
```

</details>

Cada pipeline arranca cuando un push a `main` toca su stack, calcula el plan y se detiene. Quien aprueba lo lee en los logs del paso *Plan*. Si
nadie responde en 7 días, la ejecución falla.

**Si GitHub no puede exigir aprobador**, hay que cerrar la otra puerta para que todo pase por aquí:

1. En `account-baseline.yaml`, borra la primera entrada de `Statement` de `ApplyRole`, la de OIDC. GitHub ya no podrá aplicar nada.
2. Un administrador crea el pipeline una vez en cada cuenta. Terraform muestra el plan y pide confirmación:

   ```bash
   terraform -chdir=platform/pipeline init -backend-config="$PWD/accounts/dev.s3.tfbackend"
   terraform -chdir=platform/pipeline apply -var-file="$PWD/accounts/dev.tfvars"
   ```

3. Incluye `platform/pipeline` en `stacks`. Desde ese momento, el pipeline se actualiza a sí mismo, también con aprobación.
4. En `app.yml` deja solo `pull_request`, para seguir viendo el plan antes de mezclar.

**Quién puede aprobar** lo decide este permiso. Dáselo solo a los aprobadores, y a los demás, acceso de lectura a CodePipeline:

```json
{
  "Effect": "Allow",
  "Action": "codepipeline:PutApprovalResult",
  "Resource": "arn:aws:codepipeline:eu-west-1:111111111111:*/Approve/Approve"
}
```

El `tfplan` puede contener secretos en claro: limita quién lee el bucket de artefactos. D y B comparten el nombre del proyecto
`terraform-apply`, así que en cada cuenta se elige una de las dos.

### E. EC2 con el runner de GitHub

```mermaid
graph TB
  G["GitHub"] <-->|"HTTPS saliente,<br/>long polling"| I["EC2 t4g.small<br/>runner permanente"]
  I --> R["Recurso privado"]
  T["Tú: parches, disco,<br/>versión del runner"] -.-> I
```

Despliegue de una cuenta, desde el merge. Los dos jobs corren en la misma máquina, que no se apaga:

```mermaid
sequenceDiagram
  actor P as Persona
  participant G as GitHub
  participant E as EC2 con el runner
  participant S as Bucket S3
  participant R as Recurso privado
  E->>G: conexión saliente, espera trabajo
  P->>G: merge a main
  G-->>E: job plan
  Note over E: asume terraform-plan por OIDC
  E->>R: terraform plan
  E->>S: guarda tfplan
  E-->>G: logs y huella SHA-256
  G-->>P: pide aprobación
  Note over P,E: en espera, la EC2 sigue encendida
  alt aprueba
    P->>G: Approve and deploy
    G-->>E: job apply
    Note over E: asume terraform-apply por OIDC
    S->>E: descarga tfplan
    Note over E: comprueba la huella
    E->>R: terraform apply tfplan
    E-->>G: logs y resultado
  else rechaza
    P->>G: Reject
    Note over G: termina sin aplicar nada
  end
```

- **A favor:** funciona en cualquier VPC, también en las compartidas, y no tiene límite práctico de duración.
- **En contra:** es la que más mantenimiento pide y cuesta lo mismo sin uso. Tampoco es apta para repos públicos.
- **Riesgo propio:** la máquina se reutiliza. El código de un pull request puede dejar algo que actúe después, durante un `apply` ya
  aprobado. Si te preocupa, usa una instancia para `plan` y otra para `apply`.

<details>
<summary><code>platform/ec2-runner/main.tf</code> · instancia sin puertos de entrada</summary>

```hcl
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_security_group" "runner" {
  name        = "ec2-runner"
  description = "GitHub runner, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Solo para entrar por Session Manager. Los permisos de despliegue los pide cada job por OIDC.
resource "aws_iam_role" "runner" {
  name = "ec2-runner"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.runner.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "runner" {
  name = "ec2-runner"
  role = aws_iam_role.runner.name
}

resource "aws_instance" "runner" {
  ami                    = data.aws_ssm_parameter.ami.insecure_value
  instance_type          = "t4g.small"
  subnet_id              = var.private_subnet_ids[0]
  vpc_security_group_ids = [aws_security_group.runner.id]
  iam_instance_profile   = aws_iam_instance_profile.runner.name

  metadata_options { http_tokens = "required" }
  root_block_device {
    volume_size = 20
    encrypted   = true
  }

  user_data = <<-BASH
    #!/bin/bash
    set -euo pipefail
    dnf install -y git unzip tar libicu
    install -d -o ec2-user /opt/runner && cd /opt/runner
    url=https://github.com/actions/runner/releases/download/v2.339.1
    curl -fsSL "$url/actions-runner-linux-arm64-2.339.1.tar.gz" | sudo -u ec2-user tar xz
  BASH

  lifecycle { ignore_changes = [ami, user_data] }
}

output "instance_id" { value = aws_instance.runner.id }
```

</details>

El registro se hace una vez, a mano, para que el token no acabe en el state ni en `user_data`. El token caduca en una hora:

```bash
gh api -X POST repos/ORG/REPO/actions/runners/registration-token --jq .token   # en tu equipo
aws ssm start-session --target i-0123456789abcdef0                             # entra en la instancia

cd /opt/runner
sudo -u ec2-user ./config.sh --unattended --url https://github.com/ORG/REPO --labels ec2-dev --token TOKEN
sudo ./svc.sh install ec2-user && sudo ./svc.sh start
```

Los workflows son los de la opción A. En `app.yml` se añade una línea a `with`:

```yaml
      runner: ec2-${{ matrix.env }}
```

## 5. Costes

Supuesto por cuenta y mes: **100 ejecuciones de 5 minutos**, contando cada `plan` y cada `apply` por separado, y 0,5 GB
descargados por ejecución a través de la NAT. Solo el provider de AWS pesa 158 MB comprimido.

| Opción | Cálculo | 1 cuenta | 5 cuentas |
|---|---|--:|--:|
| **A** | 500 min × 0,006 (0 en repo público) | 0–3,00 | 0–15 |
| **B** | CodeBuild 2,50 + NAT 2,40 + espera en GitHub 0–3,00 | 4,90–7,90 | 25–40 |
| **C** | CodeBuild 2,50 + NAT 2,40 | 4,90 | 25 |
| **D** | lo de C + CodePipeline V2 1,10 | 6,00 | 30 |
| **E** | t4g.small 13,43 + disco de 20 GB 1,76 + NAT 2,40 | 17,59 | 88 |

Importes en USD. Los minutos incluidos en cada plan de GitHub pueden absorber su parte.

**Lo caro es la red, no el runner.** Si faltara alguna de estas piezas, pesaría más que cualquier opción:

| Pieza | USD al mes | Cuándo hace falta |
|---|--:|---|
| NAT gateway | 35 + 0,048 por GB | la VPC no tiene salida a Internet |
| Site-to-Site VPN | 37 por conexión | la VPC tiene que llegar a on-premises |
| Transit Gateway | 37 por VPC o VPN conectada + 0,02 por GB | varias VPC comparten la salida a on-premises |
| Route 53 Resolver, salida (2 interfaces) | 183 | hay que resolver nombres DNS internos de on-premises |

GitHub anunció un cargo de 0,002 USD por minuto para runners self-hosted (afectaría a C, E, 7.1 y 7.3) y lo aplazó en diciembre de
2025. Según fuentes de terceros de noviembre y diciembre de 2026, sigue sin fecha. La opción B no registra ningún runner.

## 6. Buenas prácticas

**Ya están en la configuración de este documento:**

| Práctica | Dónde |
|---|---|
| Credenciales temporales por OIDC, sin claves guardadas | roles de 3.1 |
| **Aprobación en cada `apply`, en todas las cuentas**, exigida también por IAM | 3.4 y el rol `terraform-apply` |
| Se aplica exactamente el plan aprobado, y uno antiguo se rechaza | plan guardado y huella en los workflows; artefacto en D |
| Solo lectura hasta la aprobación | rol `terraform-plan`, y `pipeline-plan` en D |
| Un state por cuenta y por stack, versionado, cifrado, privado y con lock nativo de S3 | bucket de 3.1 y `backend` de 3.3 |
| El pipeline no puede cambiar sus propios roles ni el OIDC | política `protect-baseline` de 3.1 |
| Terraform se niega a actuar en la cuenta equivocada | `allowed_account_ids` |
| Versiones fijas: actions por SHA, Terraform exacto, provider con lock file | workflows y 3.3 |
| Primero dev; si falla o se rechaza, prod no empieza | `max-parallel: 1` |
| Sin puertos de entrada, logs con caducidad, IMDSv2 | security groups y opciones B a E |

**Añádelas antes de usarlo en producción:**

| Práctica | Cómo |
|---|---|
| **Quitar `AdministratorAccess`** de `terraform-apply`. Mientras lo tenga, `protect-baseline` evita accidentes, no a alguien con mala intención | genera la política con IAM Access Analyzer a partir del uso real y pásala en `ApplyPolicyArn`; debe incluir también lo que usa el propio pipeline (state, CodeBuild, logs, interfaces de red). Pon el límite superior con una SCP |
| Secretos fuera del state | `manage_master_user_password = true` en RDS; en el resto, *ephemeral resources* y argumentos *write-only* (`password_wo`) |
| Limitar quién lee el state | hoy lo lee cualquiera con `ReadOnlyAccess` en la cuenta. Con una CMK de KMS (1 USD al mes) solo lo leen los roles que autorices, y los dos de Terraform tienen que estar entre ellos |
| Revisar antes de mezclar | `terraform fmt -check`, `validate`, `tflint` y `trivy config` como checks obligatorios del pull request, en un workflow sin filtro `paths`: si no se ejecuta, el check se queda pendiente |
| Detectar cambios hechos a mano | un workflow con `schedule` que lance `plan -detailed-exitcode`: el código 2 significa que hay diferencias. Solo necesita `terraform-plan` |
| Auditar el acceso al state | *data events* de CloudTrail en el bucket |

## 7. Otras alternativas

```mermaid
graph TB
  N["¿Cómo llega Terraform<br/>a la red privada?"]
  N --> A["Otra máquina<br/>dentro de la cuenta"]
  N --> B["Un túnel desde<br/>el runner de GitHub"]
  N --> C["Un punto central<br/>para todas las cuentas"]
  N --> D["Otra herramienta<br/>lanza Terraform"]
  N --> E["Quitar la<br/>necesidad de red"]
  A --> A1["7.1 · 7.2 · 7.3 · 7.4"]
  B --> B1["7.5 · 7.6 · 7.7"]
  C --> C1["7.8"]
  D --> D1["7.9 · 7.10 · 7.11 · 7.12"]
  E --> E1["7.13 · 7.14 · 7.15"]
```

| Alternativa | Coste fijo, USD al mes | Mantenimiento | Quién aprueba el `apply` | Cuándo elegirla |
|---|--:|---|---|---|
| 7.1 EC2 efímeros | ≈ 0 | alto | GitHub | mucho volumen |
| 7.2 Fargate | 0 | medio | GitHub, pero no el plan exacto | VPC compartida o sin NAT |
| 7.3 Runners en EKS | 73 + nodos | alto | GitHub | ya hay EKS en cada cuenta |
| 7.4 Run Command | 0 | bajo | GitHub, pero sin ver un plan | solución provisional |
| 7.5 VPN en el job | 73 | medio | GitHub | transición corta |
| 7.6 Túnel de SSM | 7 | bajo | GitHub | uno o dos destinos fijos |
| 7.7 Red de Azure | VPN entre nubes | alto | GitHub | ya usas Azure |
| 7.8 CodeBuild central | 219 con TGW | bajo | GitHub | el TGW ya está pagado |
| 7.9 HCP Terraform | según recursos | medio | HCP Terraform, **con cualquier plan de GitHub** | quieres políticas y aprobaciones gestionadas |
| 7.10 Service Catalog | el motor | alto | **nadie**: lanza quien tiene acceso | autoservicio para personas |
| 7.11 Atlantis | 29 + balanceador | medio | la revisión del pull request | el equipo trabaja en el pull request |
| 7.12 AFT | Control Tower | alto | la revisión del pull request | se crean cuentas a menudo |
| 7.13 Endpoint público | 0 | ninguno | GitHub | dev |
| 7.14 GitOps | 0 sobre EKS | bajo | quien sincroniza en Argo CD | cargas en Kubernetes |
| 7.15 CloudShell | 0 | ninguno | la misma persona que lanza | emergencias |

Donde pone GitHub valen las condiciones de [3.4](#34-aprobación-obligatoria-en-cada-apply): repo público o Enterprise. **7.10 y 7.15 no cumplen el
requisito de aprobación**; quedan como referencia.

Todas parten de la [capa 0](#31-capa-0-credenciales-y-state), salvo que se diga otra cosa. El HCL va debajo de la cabecera de
3.3.

### Otra máquina dentro de la cuenta

#### 7.1 Runners EC2 efímeros con autoescalado

```mermaid
graph LR
  G["GitHub<br/>webhook"] --> L["API Gateway<br/>y Lambda"]
  L --> Q["SQS"]
  Q --> S["Lambda<br/>de escalado"]
  S --> E["EC2 Spot<br/>un job y muere"]
```

Es la opción E sin restos entre jobs ni instancia encendida. A cambio hay Lambdas, colas y una GitHub App que
mantener **por cuenta**. Solo para repos privados.

El módulo necesita el código de sus Lambdas antes del `plan`. Haz una copia de `terraform.yml` para este stack y añade este paso en los dos
jobs, antes de `init`:

```yaml
      - run: |
          url=https://github.com/github-aws-runners/terraform-aws-github-runner/releases/download/v8.1.2
          for name in webhook runners runner-binaries-syncer; do
            curl -fsSL "$url/$name.zip" -o "$STACK/$name.zip"
          done
```

```hcl
variable "webhook_secret" {
  type      = string
  sensitive = true
}
variable "app_key_base64" {
  type      = string
  sensitive = true
}

module "runners" {
  source  = "github-aws-runners/github-runner/aws"
  version = "8.1.2"

  aws_region = var.region
  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids
  prefix     = "gh-${var.environment}"

  github_app = {
    id             = "123456" # App ID de tu GitHub App
    key_base64     = var.app_key_base64
    webhook_secret = var.webhook_secret
  }

  webhook_lambda_zip                = "webhook.zip"
  runners_lambda_zip                = "runners.zip"
  runner_binaries_syncer_lambda_zip = "runner-binaries-syncer.zip"

  enable_ephemeral_runners = true # una maquina por job
  runner_extra_labels      = ["ec2-${var.environment}"]
  instance_types           = ["m7i.large", "m6i.large"]
  runners_maximum_count    = 3

  create_service_linked_role_spot = true # false si la cuenta ya ha usado Spot
}

output "webhook_url" { value = module.runners.webhook.endpoint } # se pone en la GitHub App
```

Las dos variables sensibles salen de secrets de GitHub. En el job `plan` de esa copia, `env` define `TF_VAR_app_key_base64` y
`TF_VAR_webhook_secret`; en quien la llama, `secrets: inherit`.

En la GitHub App, activa el evento *Workflow job* y pon `webhook_url` como destino. En `app.yml`, añade
`runner: ec2-${{ matrix.env }}` a `with`.

#### 7.2 Tarea de Fargate

```mermaid
graph LR
  J["Job de GitHub"] -->|"sube el zip"| S["S3"]
  J -->|"ecs run-task"| F["Tarea Fargate<br/>en la VPC"]
  S --> F
  F --> R["Recurso privado"]
```

El patrón de B con cómputo más barato: 0,33 USD por 500 minutos con 1 vCPU y 2 GB. Funciona en **subredes compartidas** y,
con `assignPublicIp = "ENABLED"` en una subred pública, también **sin NAT**. La espera, los logs y el código de salida hay que
programarlos.

<details>
<summary><code>platform/fargate/main.tf</code> · clúster, tareas y roles</summary>

```hcl
resource "aws_security_group" "task" {
  name        = "terraform-task"
  description = "Terraform task, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_cloudwatch_log_group" "task" {
  name              = "/ecs/terraform"
  retention_in_days = 30
}

resource "aws_ecs_cluster" "terraform" { name = "terraform" }

# execution arranca las tareas; plan y apply son los permisos con los que corre cada una.
locals {
  roles = {
    execution = "service-role/AmazonECSTaskExecutionRolePolicy"
    plan      = "ReadOnlyAccess"
    apply     = "AdministratorAccess" # punto de partida: acotala
  }
  commands = {
    plan  = "plan -lock=false"
    apply = "apply -auto-approve -lock-timeout=5m"
  }
}

resource "aws_iam_role" "ecs" {
  for_each = local.roles
  name     = "ecs-terraform-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = var.account_id } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs" {
  for_each   = local.roles
  role       = aws_iam_role.ecs[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value}"
}

# Dos tareas: terraform-plan y terraform-apply.
resource "aws_ecs_task_definition" "terraform" {
  for_each                 = local.commands
  family                   = "terraform-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 1024
  memory                   = 2048
  execution_role_arn       = aws_iam_role.ecs["execution"].arn
  task_role_arn            = aws_iam_role.ecs[each.key].arn

  container_definitions = jsonencode([{
    name       = "terraform"
    image      = "public.ecr.aws/hashicorp/terraform:1.17.3"
    entryPoint = ["sh", "-ec"]
    command = [<<-SH
      mkdir /work && cd /work
      wget -qO source.zip "$SOURCE_URL" && unzip -q source.zip
      terraform -chdir="$STACK" init -backend-config="$PWD/accounts/$TF_ENV.s3.tfbackend"
      terraform -chdir="$STACK" ${each.value} -input=false -var-file="$PWD/accounts/$TF_ENV.tfvars"
    SH
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.task.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "run"
      }
    }
  }])
}

# Lo que el job necesita para lanzar la tarea.
output "network" {
  value = jsonencode({ awsvpcConfiguration = {
    subnets        = var.private_subnet_ids
    securityGroups = [aws_security_group.task.id]
    assignPublicIp = "DISABLED"
  } })
}
```

</details>

En `terraform-private.yml`, este script sustituye al paso de CodeBuild en los dos jobs. `NETWORK` es el output `network`; guárdalo como
variable del repositorio para cada cuenta:

```bash
#!/usr/bin/env bash
# Uso: run.sh plan|apply
# Variables del job: SOURCE (bucket/clave del zip ya subido), STACK, TF_ENV y NETWORK (output network).
set -euo pipefail

url=$(aws s3 presign "s3://$SOURCE" --expires-in 900)
overrides=$(jq -n --arg url "$url" --arg stack "$STACK" --arg env "$TF_ENV" \
  '{containerOverrides: [{name: "terraform", environment: [
     {name: "SOURCE_URL", value: $url}, {name: "STACK", value: $stack}, {name: "TF_ENV", value: $env}]}]}')

task=$(aws ecs run-task --cluster terraform --task-definition "terraform-$1" --launch-type FARGATE \
  --network-configuration "$NETWORK" --overrides "$overrides" --query 'tasks[0].taskArn' --output text)
[ "$task" != None ] # no habia capacidad o faltaba un permiso

describe() { aws ecs describe-tasks --cluster terraform --tasks "$task" --query "tasks[0].$1" --output text; }
until [ "$(describe lastStatus)" = STOPPED ]; do sleep 10; done
aws logs tail /ecs/terraform --since 2h --log-stream-names "run/terraform/${task##*/}"
[ "$(describe 'containers[0].exitCode')" = 0 ]
```

Cambian otras dos cosas en ese workflow:

- **El `apply` recalcula el plan después de la aprobación**, porque la imagen no trae AWS CLI para guardar el fichero en S3. Se aprueba el
  despliegue, no el plan exacto. Sobra el paso `save`, y `apply` sube el código con `git archive`, igual que `plan`, pero a `runs/apply/`.
- `terraform-plan` necesita permiso para lanzar su tarea: `ecs:RunTask` sobre `terraform-plan`, e `iam:PassRole` sobre
  `ecs-terraform-plan` y `ecs-terraform-execution`. **Nunca sobre `terraform-apply`**: un pull request podría desplegar.

#### 7.3 Runners en Kubernetes (Actions Runner Controller)

```mermaid
graph LR
  G["GitHub"] <--> C["Controlador ARC<br/>en EKS"]
  C --> P1["Pod runner"]
  C --> P2["Pod runner"]
  P1 --> R["Recurso privado"]
```

Tiene sentido si cada cuenta ya mantiene un clúster de EKS. No puede crear el clúster en el que vive, así que ese queda para
la opción A.

```bash
helm install arc oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  --version 0.15.1 --namespace arc-systems --create-namespace

kubectl create namespace arc-runners
kubectl create secret generic github-app --namespace arc-runners \
  --from-literal=github_app_id=123456 \
  --from-literal=github_app_installation_id=7891011 \
  --from-file=github_app_private_key=app.private-key.pem

helm install eks-dev oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version 0.15.1 --namespace arc-runners \
  --set githubConfigUrl=https://github.com/ORG/REPO \
  --set githubConfigSecret=github-app \
  --set minRunners=0 --set maxRunners=3
```

En `app.yml`, añade `runner: eks-${{ matrix.env }}` a `with`: es el nombre de la segunda instalación de Helm. Solo para repos privados.

#### 7.4 Run Command sobre una instancia existente

```mermaid
graph LR
  J["Job de GitHub"] -->|"ssm send-command"| S["Systems Manager"]
  S --> I["Instancia que<br/>ya está en la VPC"]
  I -->|"terraform apply"| R["Recurso privado"]
```

Coste cero si la instancia ya existe, sin puertos abiertos y sin registrar runners. Debe tener SSM Agent, Terraform, AWS CLI y
`unzip`, y un rol con permiso para desplegar y para escribir en CloudWatch Logs. Ese permiso es permanente: es lo peor de esta
alternativa.

El script va en el job `apply` de una copia de `terraform-private.yml`, después de la aprobación, y antes se sube el código con `git archive`.
No hay job `plan`. **Quien aprueba no ve un plan**: `terraform-plan` no debe poder enviar comandos a una
instancia con permisos de despliegue, porque un pull request también podría.

```bash
#!/usr/bin/env bash
# Variables del job: INSTANCE_ID, SOURCE (bucket/clave del zip ya subido), STACK y TF_ENV.
set -euo pipefail

parameters=$(jq -n --arg s "$SOURCE" --arg stack "$STACK" --arg env "$TF_ENV" '{
  executionTimeout: ["3600"],
  commands: [
    "set -eu; cd $(mktemp -d)",
    "aws s3 cp s3://\($s) source.zip --quiet && unzip -q source.zip",
    "terraform -chdir=\($stack) init -no-color -backend-config=$PWD/accounts/\($env).s3.tfbackend",
    "terraform -chdir=\($stack) apply -no-color -auto-approve -input=false -var-file=$PWD/accounts/\($env).tfvars"
  ]}')

id=$(aws ssm send-command --document-name AWS-RunShellScript --instance-ids "$INSTANCE_ID" \
  --parameters "$parameters" --cloud-watch-output-config CloudWatchOutputEnabled=true \
  --query Command.CommandId --output text)

status=Pending
while [[ $status =~ ^(Pending|InProgress|Delayed)$ ]]; do
  sleep 10
  status=$(aws ssm get-command-invocation --command-id "$id" --instance-id "$INSTANCE_ID" --query Status --output text)
done
aws logs tail /aws/ssm/AWS-RunShellScript --since 1h --log-stream-name-prefix "$id"
[ "$status" = Success ]
```

### Un túnel desde el runner de GitHub

#### 7.5 Cliente VPN dentro del job

```mermaid
graph LR
  J["Runner de GitHub<br/>+ cliente VPN"] -->|"túnel"| V["AWS<br/>Client VPN"]
  V --> R["Recurso privado"]
```

Es el cambio más pequeño si hoy ya se usa una VPN. Cuesta 73 USD al mes por subred asociada, más 0,05 por hora de conexión.
Obliga a guardar en GitHub un certificado de larga duración, y los fallos del túnel se confunden con fallos de Terraform.

Este paso se añade a una copia de `terraform.yml`, en los dos jobs y antes de `terraform init`. Quien la llama necesita `secrets: inherit`:

```yaml
      - name: Connect VPN
        env:
          OVPN: ${{ secrets.OVPN_CONFIG }} # fichero .ovpn completo, con certificado y clave
        run: |
          sudo apt-get update -q && sudo apt-get install -yq openvpn
          install -m 600 /dev/null client.ovpn && printf '%s\n' "$OVPN" > client.ovpn
          sudo openvpn --config client.ovpn --daemon --log /tmp/vpn.log
          timeout 60 bash -c 'until sudo grep -q "Initialization Sequence Completed" /tmp/vpn.log; do sleep 2; done'
```

Si todavía no hay endpoint:

```hcl
variable "server_certificate_arn" { type = string } # certificados importados en ACM
variable "client_ca_arn" { type = string }

resource "aws_ec2_client_vpn_endpoint" "ci" {
  description            = "GitHub Actions"
  vpc_id                 = var.vpc_id
  client_cidr_block      = "10.250.0.0/22" # que no se solape con la VPC
  server_certificate_arn = var.server_certificate_arn
  split_tunnel           = true # solo el trafico de la VPC va por el tunel

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.client_ca_arn
  }
  connection_log_options { enabled = false }
}

resource "aws_ec2_client_vpn_network_association" "ci" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ci.id
  subnet_id              = var.private_subnet_ids[0]
}

data "aws_vpc" "this" { id = var.vpc_id }

resource "aws_ec2_client_vpn_authorization_rule" "ci" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ci.id
  target_network_cidr    = data.aws_vpc.this.cidr_block
  authorize_all_groups   = true
}
```

#### 7.6 Túnel de Session Manager

```mermaid
graph LR
  J["Runner de GitHub<br/>localhost:5432"] -->|"ssm start-session<br/>port forwarding"| B["EC2 pequeña<br/>con SSM Agent"]
  B --> R["RDS o API de EKS<br/>privados"]
```

Permisos por IAM y OIDC, sin claves ni puertos de entrada. La instancia cuesta 7,42 USD al mes. Redirige **un host y un puerto por
túnel**. Con EKS hay que indicar además `tls_server_name` en el provider, porque el certificado no es de `localhost`.

Este paso se añade a una copia de `terraform.yml`, en los dos jobs y después de las credenciales:

```yaml
      - name: Open tunnel
        env:
          BASTION: i-0123456789abcdef0
          DB_HOST: app.abcdefghijkl.eu-west-1.rds.amazonaws.com
        run: |
          aws ssm start-session --target "$BASTION" \
            --document-name AWS-StartPortForwardingSessionToRemoteHost \
            --parameters "host=$DB_HOST,portNumber=5432,localPortNumber=5432" > /tmp/tunnel.log 2>&1 &
          timeout 30 bash -c 'until nc -z localhost 5432; do sleep 1; done'
      # Desde aqui, terraform usa localhost:5432 como host de la base de datos.
```

<details>
<summary><code>platform/bastion/main.tf</code> · la instancia del túnel</summary>

```hcl
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_security_group" "bastion" {
  name        = "ssm-bastion"
  description = "SSM tunnel, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_iam_role" "bastion" {
  name = "ssm-bastion"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "bastion" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  name = "ssm-bastion"
  role = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                    = data.aws_ssm_parameter.ami.insecure_value
  instance_type          = "t4g.micro"
  subnet_id              = var.private_subnet_ids[0]
  vpc_security_group_ids = [aws_security_group.bastion.id]
  iam_instance_profile   = aws_iam_instance_profile.bastion.name
  metadata_options { http_tokens = "required" }
  root_block_device { encrypted = true }
  lifecycle { ignore_changes = [ami] }
}
```

</details>

La base de datos debe admitir el security group `ssm-bastion`. `terraform-plan` no puede abrir túneles con `ReadOnlyAccess`:
añádele `ssm:StartSession` sobre esa instancia y ese documento, y `ssm:TerminateSession` sobre sus sesiones.

#### 7.7 Runners de GitHub en una red de Azure

```mermaid
graph LR
  J["Larger runner<br/>de GitHub"] --> AZ["VNET de Azure"]
  AZ -->|"VPN entre nubes"| AWS["VPC de AWS"]
  AWS --> R["Recurso privado"]
```

La red privada que GitHub ofrece para sus propios runners es la de Azure, y solo con *larger runners*. Interesa si ya hay una
VNET conectada con AWS; si no, añade otra nube y otra VPN.

```bash
az provider register --namespace GitHub.Network

az network vnet subnet update --resource-group ci --vnet-name ci --name runners \
  --delegations GitHub.Network/networkSettings

# businessId: databaseId de la organizacion, que se lee con la API GraphQL de GitHub.
ORG_ID=$(gh api graphql -f query='{organization(login:"ORG"){databaseId}}' --jq .data.organization.databaseId)
SUBNET_ID=$(az network vnet subnet show --resource-group ci --vnet-name ci --name runners --query id -o tsv)

az resource create --resource-group ci --name github-runners \
  --resource-type GitHub.Network/networkSettings --api-version 2024-04-02 --is-full-object \
  --properties "{\"location\":\"westeurope\",\"properties\":{\"subnetId\":\"$SUBNET_ID\",\"businessId\":\"$ORG_ID\"}}" \
  --query tags.GitHubId -o tsv
```

El valor que devuelve se pega en GitHub, en *Organization settings → Hosted compute networking*. Después se crea un runner group
con esa red y un larger runner dentro, y su nombre va en `runner`, en el `with` de `app.yml`.

### Un punto central para todas las cuentas

#### 7.8 Un solo CodeBuild en una cuenta de herramientas

```mermaid
graph TB
  J["Job de GitHub"] --> CB["CodeBuild en la<br/>cuenta de herramientas"]
  CB -->|"asume rol"| D["Cuenta dev"]
  CB -->|"asume rol"| P["Cuenta prod"]
  CB --> T["Transit Gateway"]
  T --> VD["VPC dev"]
  T --> VP["VPC prod"]
```

Un único entorno que mantener, pero necesita red hacia todas las VPC: con Transit Gateway y 5 cuentas, unos 219 USD al mes solo en
conexiones. También concentra el riesgo, porque quien controle ese build alcanza todas las cuentas.

La capa 1 de B se despliega solo en la cuenta de herramientas, con un rol propio `terraform-central` en `service_role`. Cada stack
asume el rol de la cuenta de destino, tanto en el provider como en el backend:

```hcl
variable "account_id" { type = string }
variable "region" { type = string }

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
  assume_role {
    role_arn = "arn:aws:iam::${var.account_id}:role/terraform-apply"
  }
}
```

`accounts/dev.s3.tfbackend`:

```hcl
bucket      = "tfstate-111111111111-eu-west-1"
region      = "eu-west-1"
assume_role = { role_arn = "arn:aws:iam::111111111111:role/terraform-apply" }
```

Y en `account-baseline.yaml`, el rol `terraform-apply` confía en el central, con una entrada más en `Statement`. Lo mismo en
`terraform-plan`, con otro rol central de solo lectura:

```yaml
          - Effect: Allow
            Principal: {AWS: 'arn:aws:iam::333333333333:role/terraform-central'}
            Action: sts:AssumeRole
```

### Otra herramienta lanza Terraform

#### 7.9 HCP Terraform con agentes

```mermaid
graph LR
  G["GitHub"] --> H["HCP Terraform<br/>state, plan, aprobación"]
  H <-->|"HTTPS saliente"| A["Agente en la VPC<br/>de cada cuenta"]
  A --> R["Recurso privado"]
```

Aporta state gestionado, aprobaciones y políticas. Según fuentes de terceros, es gratis hasta 500 recursos con un agente a la vez, y
después cuesta desde 0,10 USD por recurso y mes. El agente **también tiene que existir antes**.

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    tfe = { source = "hashicorp/tfe", version = "~> 0.60" }
  }
}

# Los workspaces y el token se crean una vez, con un token de administrador de HCP Terraform.
resource "tfe_agent_pool" "dev" {
  name         = "aws-dev"
  organization = "ORG"
}

resource "tfe_agent_token" "dev" {
  agent_pool_id = tfe_agent_pool.dev.id
  description   = "aws-dev"
}

resource "tfe_workspace" "app" {
  name              = "app-dev"
  organization      = "ORG"
  working_directory = "stacks/app"
  auto_apply        = false # cada apply espera a que alguien lo confirme
  vcs_repo {
    identifier                 = "ORG/REPO"
    github_app_installation_id = "ghain-XXXXXXXXXXXX"
  }
}

resource "tfe_workspace_settings" "app" {
  workspace_id   = tfe_workspace.app.id
  execution_mode = "agent"
  agent_pool_id  = tfe_agent_pool.dev.id
}

output "agent_token" {
  value     = tfe_agent_token.dev.token
  sensitive = true
}
```

`terraform output -raw agent_token` da el valor de `TFC_AGENT_TOKEN`. En la VPC de la cuenta, el agente corre en cualquier máquina con
Docker:

```bash
docker run -d --network host --restart unless-stopped \
  -e TFC_AGENT_TOKEN -e TFC_AGENT_NAME=aws-dev hashicorp/tfc-agent:1.34.0
```

Por defecto, Terraform usa el rol de esa máquina, que tendría permisos de despliegue permanentes. Es mejor activar las [credenciales
dinámicas](https://developer.hashicorp.com/terraform/cloud-docs/dynamic-provider-credentials/aws-configuration) de HCP Terraform, que también funcionan con OIDC. Cada `apply` espera a que alguien con permiso lo confirme en HCP Terraform (`auto_apply = false`). Los stacks van sin bloque `backend`, porque el state lo guarda HCP Terraform, y los valores de `accounts/dev.tfvars` se dan de alta como
variables del workspace.

#### 7.10 Service Catalog

```mermaid
graph LR
  GH["GitHub publica<br/>la versión"] --> P["Producto Terraform<br/>en el catálogo"]
  P -->|"compartido"| U["Usuario en su cuenta<br/>pulsa Launch"]
  U --> E["Motor de Terraform<br/>en la cuenta central"]
  E --> R["Recursos en<br/>la cuenta"]
```

Sirve si «lanzar desde cada cuenta» significa que **una persona** elige y lanza un producto aprobado. Antes hay que instalar el
[motor de referencia de AWS](https://github.com/aws-samples/service-catalog-engine-for-terraform-os) en la cuenta central y
mantenerlo. Demasiado para 5 cuentas, y **no tiene un paso de aprobación propio**.

```hcl
variable "artifact_url" { type = string } # https://BUCKET.s3.eu-west-1.amazonaws.com/app-1.0.0.tar.gz
variable "ou_arn" { type = string }       # la OU cuyas cuentas pueden lanzarlo

resource "aws_servicecatalog_portfolio" "platform" {
  name          = "platform"
  provider_name = "Platform team"
}

resource "aws_servicecatalog_product" "app" {
  name  = "app"
  owner = "Platform team"
  type  = "EXTERNAL" # Terraform, ejecutado por el motor instalado en esta cuenta

  provisioning_artifact_parameters {
    name         = "1.0.0"
    type         = "EXTERNAL"
    template_url = var.artifact_url
  }
}

resource "aws_servicecatalog_product_portfolio_association" "app" {
  portfolio_id = aws_servicecatalog_portfolio.platform.id
  product_id   = aws_servicecatalog_product.app.id
}

resource "aws_servicecatalog_portfolio_share" "ou" {
  portfolio_id     = aws_servicecatalog_portfolio.platform.id
  type             = "ORGANIZATIONAL_UNIT"
  principal_id     = var.ou_arn
  share_principals = true
}

# Quien puede lanzarlo: el rol con este nombre en cada cuenta.
resource "aws_servicecatalog_principal_portfolio_association" "users" {
  portfolio_id   = aws_servicecatalog_portfolio.platform.id
  principal_arn  = "arn:aws:iam:::role/catalog-user"
  principal_type = "IAM_PATTERN"
}

# Con que permisos se despliega: el rol con este nombre en cada cuenta.
resource "aws_servicecatalog_constraint" "launch" {
  portfolio_id = aws_servicecatalog_portfolio.platform.id
  product_id   = aws_servicecatalog_product.app.id
  type         = "LAUNCH"
  parameters   = jsonencode({ LocalRoleName = "catalog-launch" })
  depends_on   = [aws_servicecatalog_product_portfolio_association.app]
}
```

El artefacto se publica desde GitHub con `tar czf app-1.0.0.tar.gz -C stacks/app .` y `aws s3 cp`. Los roles `catalog-user` y
`catalog-launch` tienen que existir en cada cuenta: añádelos a `account-baseline.yaml`. El segundo debe confiar en Service Catalog y en
el motor.

#### 7.11 Atlantis

```mermaid
graph LR
  PR["Pull request<br/>atlantis apply"] -->|"webhook entrante"| A["Atlantis en Fargate,<br/>siempre encendido"]
  A --> R["Recurso privado"]
  A -->|"comenta el plan"| PR
```

Cómodo para revisar y aplicar planes desde el pull request. Es un servicio encendido, con permisos de despliegue y accesible desde
Internet: unos 29 USD al mes de Fargate, más el balanceador, **por cuenta**. Limita la entrada a las IP de los webhooks de
GitHub.

```hcl
variable "public_subnet_ids" { type = list(string) }
variable "zone_id" { type = string }
variable "github_token_secret_arn" { type = string }
variable "webhook_secret_arn" { type = string }

module "atlantis" {
  source  = "terraform-aws-modules/atlantis/aws"
  version = "5.1.2"

  name                    = "atlantis"
  vpc_id                  = var.vpc_id
  certificate_domain_name = "atlantis.example.com"
  route53_zone_id         = var.zone_id

  alb = { subnet_ids = var.public_subnet_ids } # GitHub tiene que poder llamar al webhook

  atlantis = {
    environment = [
      { name = "ATLANTIS_GH_USER", value = "ci-bot" },
      { name = "ATLANTIS_REPO_ALLOWLIST", value = "github.com/ORG/REPO" },
      { name = "ATLANTIS_REPO_CONFIG_JSON", value = jsonencode({
        repos = [{ id = "github.com/ORG/REPO", apply_requirements = ["approved", "mergeable"] }]
      }) },
    ]
    secrets = [
      { name = "ATLANTIS_GH_TOKEN", valueFrom = var.github_token_secret_arn },
      { name = "ATLANTIS_GH_WEBHOOK_SECRET", valueFrom = var.webhook_secret_arn },
    ]
  }

  service = {
    subnet_ids              = var.private_subnet_ids
    task_exec_secret_arns   = [var.github_token_secret_arn, var.webhook_secret_arn]
    tasks_iam_role_policies = { deploy = "arn:aws:iam::aws:policy/AdministratorAccess" } # acotala
  }
}
```

`apply_requirements` impide `atlantis apply` hasta que el pull request está aprobado. Después, crea el webhook del repositorio hacia `https://atlantis.example.com/events`.

#### 7.12 Account Factory for Terraform (AFT)

```mermaid
graph LR
  G["Petición de cuenta<br/>en GitHub"] --> AFT["AFT en su<br/>propia cuenta"]
  AFT --> CT["Control Tower<br/>crea la cuenta"]
  CT --> B["Personalización<br/>con Terraform"]
```

Automatiza el **nacimiento** de las cuentas, no los despliegues posteriores: sustituiría a la capa 0. Exige Control Tower y compensa
cuando se crean cuentas a menudo. Se aplica desde la cuenta de gestión, con la cuenta dedicada a AFT ya creada, y al terminar hay que
autorizar en la consola la conexión con GitHub. Sus pipelines aplican sin detenerse: la aprobación es la del pull request, así que protege `main`
en los cuatro repositorios.

```hcl
module "aft" {
  source  = "aws-ia/control_tower_account_factory/aws"
  version = "1.24.0"

  ct_home_region            = "eu-west-1"
  ct_management_account_id  = "999999999999"
  log_archive_account_id    = "888888888888"
  audit_account_id          = "777777777777"
  aft_management_account_id = "666666666666" # cuenta dedicada a AFT

  vcs_provider                                  = "github"
  account_request_repo_name                     = "ORG/aft-account-request"
  global_customizations_repo_name               = "ORG/aft-global-customizations"
  account_customizations_repo_name              = "ORG/aft-account-customizations"
  account_provisioning_customizations_repo_name = "ORG/aft-account-provisioning-customizations"
}
```

### Quitar la necesidad de red

#### 7.13 Endpoint público protegido por IAM

```mermaid
graph LR
  J["Runner de GitHub"] -->|"TLS + IAM"| E["Endpoint público<br/>de EKS"]
  E --> K["Clúster"]
  X["Cualquiera<br/>sin IAM"] -.->|"rechazado"| E
```

Coste cero, y lo más simple para EKS: basta la opción A. Las IP de los runners estándar cambian, así que no es viable filtrar por IP
y el endpoint queda accesible desde Internet, protegido solo por la autenticación. Aceptable en dev; en prod suele chocar con la
política de seguridad.

```hcl
variable "cluster_role_arn" { type = string }

resource "aws_eks_cluster" "this" {
  name     = "app-${var.environment}"
  role_arn = var.cluster_role_arn

  vpc_config {
    subnet_ids              = var.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true # la puerta es IAM, no la red
  }
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false # los accesos, solo los de abajo
  }
}

# Los unicos accesos: lectura para el pull request, administracion para main.
locals {
  access = {
    terraform-plan  = "AmazonEKSAdminViewPolicy"
    terraform-apply = "AmazonEKSClusterAdminPolicy"
  }
}

resource "aws_eks_access_entry" "terraform" {
  for_each      = local.access
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = "arn:aws:iam::${var.account_id}:role/${each.key}"
}

resource "aws_eks_access_policy_association" "terraform" {
  for_each      = local.access
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.terraform[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/${each.value}"
  access_scope { type = "cluster" }
}
```

#### 7.14 GitOps: que el clúster tire de los cambios

```mermaid
graph RL
  A["Argo CD dentro<br/>del clúster"] -->|"lee por HTTPS"| G["Repositorio<br/>en GitHub"]
  A --> K["Aplica en<br/>el clúster"]
```

Nadie entra en la red: es el clúster quien sale a buscar los cambios. Terraform crea el clúster e instala Argo CD, y lo demás se
despliega con un commit y una sincronización aprobada por una persona: `argocd app sync app`. **Los despliegues privados se reducen a esa instalación inicial**, así que combina bien con B. Si el
repositorio es privado, Argo CD necesita además una credencial de lectura.

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: app
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/ORG/REPO.git
    targetRevision: main
    path: deploy/dev
  destination:
    server: https://kubernetes.default.svc
    namespace: app
  syncPolicy: # sin "automated": cada cambio espera a que alguien lo sincronice
    syncOptions: [CreateNamespace=true]
```

#### 7.15 CloudShell dentro de la VPC

```mermaid
graph LR
  P["Persona con<br/>Identity Center"] --> C["CloudShell<br/>en la VPC"]
  C -->|"terraform apply"| R["Recurso privado"]
```

No es un pipeline, y no deja registro en GitHub: es la **vía de emergencia** que conviene tener documentada. También sirve para
comprobar, antes de construir nada, si la VPC alcanza un destino. Terraform pide confirmación, pero la da la misma persona. El entorno se crea en la consola de CloudShell (*Create VPC
environment*), no conserva ficheros y necesita NAT.

```bash
curl -fsSLO https://releases.hashicorp.com/terraform/1.17.3/terraform_1.17.3_linux_amd64.zip
curl -fsSL https://releases.hashicorp.com/terraform/1.17.3/terraform_1.17.3_SHA256SUMS | sha256sum -c --ignore-missing
mkdir -p ~/bin && unzip -oq terraform_1.17.3_linux_amd64.zip terraform -d ~/bin

git clone https://github.com/ORG/REPO.git
cd REPO
~/bin/terraform -chdir=stacks/app init -backend-config="$PWD/accounts/dev.s3.tfbackend"
~/bin/terraform -chdir=stacks/app apply -var-file="$PWD/accounts/dev.tfvars"
```

## 8. Plan de implantación

```mermaid
graph TB
  F1["1 · Clasificar stacks<br/>con y sin red privada"] --> F0["2 · Decidir dónde<br/>se aprueba"]
  F0 --> F2["3 · Capa 0 en dev"]
  F2 --> F3["4 · Un stack con<br/>la opción A"]
  F3 --> F4["5 · platform.yml y un<br/>stack con la opción B"]
  F4 --> F5{"¿Llega al<br/>recurso?"}
  F5 -->|"no"| F6["Revisar security group,<br/>rutas y DNS"]
  F6 --> F4
  F5 -->|"sí"| F7["6 · Resto de cuentas<br/>y retirar la VPN"]
```

1. **Clasifica los stacks** con el apartado 2.
2. **Decide dónde se aprueba** con la tabla de [3.4](#34-aprobación-obligatoria-en-cada-apply): de eso depende que uses A y B, o D.
3. **Capa 0 solo en dev.** Comprueba antes que las SCP de la organización permiten OIDC, CodeBuild y StackSets.
4. **Un stack sin red privada.** Valida OIDC, roles, state y aprobación sin mezclar problemas de red. Prueba también a rechazar: no debe
   aplicarse nada.
5. **Uno privado.** El primer despliegue de `platform` crea el entorno; a partir de ahí, `plan` ya funciona en los pull
   requests.
6. **Las demás cuentas**, y retira el cliente VPN cuando ningún stack lo use.

**Cuenta nueva:** una línea en `bootstrap/main.tf`, dos ficheros en `accounts/` y una línea en el `matrix` de `platform.yml`. Cuando
termine ese workflow, añade la cuenta al `matrix` de tus stacks.

**Ejecuciones de más de una hora:** la sesión de AWS del job caduca a los 60 minutos. El build continúa, pero el job deja de seguirlo.
Amplía `MaxSessionDuration` en el rol, `role-duration-seconds` en el workflow y `build_timeout` en CodeBuild.

## 9. Qué está comprobado y qué falta por confirmar

**Comprobado sin desplegar:** todo el HCL pasa `terraform validate`, la plantilla pasa `cfn-lint`, los workflows `actionlint` y los
scripts `shellcheck`. De los comandos sueltos (`az`, `helm`, `gh`, `docker`) solo se ha contrastado la sintaxis con la documentación. **Nada se
ha ejecutado en AWS, Azure ni GitHub**: pruébalo primero en dev.

**Por confirmar:**

1. **¿Alguna VPC es compartida?** Si el propietario de la subred es otra cuenta, no sirven B, C ni D:
   `aws ec2 describe-subnets --query 'Subnets[].[SubnetId,OwnerId]' --output text`.
2. **¿Algún stack llega a on-premises?** Si es así, hay que saber si la VPC ya tiene ruta.
3. **¿El repositorio será público o privado, y con qué plan de GitHub?** Es lo primero que hay que saber: decide si la aprobación se hace en
   GitHub (A y B) o en AWS (D).
4. **¿Quién aprueba en cada cuenta?** Hacen falta al menos dos personas si nadie puede aprobar lo suyo.

## Fuentes

**Buenas prácticas:** [Terraform en AWS, Prescriptive Guidance](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/introduction.html)
([seguridad](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/security.html),
[backend](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/backend.html)) ·
[Terraform en automatización](https://developer.hashicorp.com/terraform/tutorials/automation/automate-terraform) ·
[backend S3](https://developer.hashicorp.com/terraform/language/backend/s3) ·
[datos sensibles en Terraform](https://developer.hashicorp.com/terraform/language/manage-sensitive-data) ·
[uso seguro de GitHub Actions](https://docs.github.com/en/actions/reference/security/secure-use)

**OIDC y environments:** [OIDC de GitHub en AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws) ·
[claims de OIDC](https://docs.github.com/en/actions/reference/security/oidc) ·
[condiciones de IAM para GitHub](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_iam-condition-keys.html) ·
[environments por plan](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments) ·
[revisar despliegues](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/review-deployments) ·
[aprobación en CodePipeline](https://docs.aws.amazon.com/codepipeline/latest/userguide/approvals.html)

**Servicios de AWS:** [CodeBuild en VPC y sus límites](https://docs.aws.amazon.com/codebuild/latest/userguide/vpc-support.html) ·
[action aws-codebuild-run-build](https://github.com/aws-actions/aws-codebuild-run-build) ·
[runner de GitHub en CodeBuild](https://docs.aws.amazon.com/codebuild/latest/userguide/action-runner.html) ·
[conexiones de CodePipeline con GitHub](https://docs.aws.amazon.com/codepipeline/latest/userguide/connections-github.html) ·
[servicios en subredes compartidas](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-sharing-service-behavior.html) ·
[StackSets con Organizations](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/stacksets-orgs-activate-trusted-access.html) ·
[port forwarding de Session Manager](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html) ·
[CloudShell en VPC](https://docs.aws.amazon.com/cloudshell/latest/userguide/using-cshell-in-vpc.html) ·
[endpoint de EKS](https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html)

**Alternativas:** [runners EC2 efímeros](https://github.com/github-aws-runners/terraform-aws-github-runner) ·
[Actions Runner Controller](https://docs.github.com/en/actions/concepts/runners/actions-runner-controller) ·
[Client VPN](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/what-is.html) ·
[red privada de Azure](https://docs.github.com/en/organizations/managing-organization-settings/about-azure-private-networking-for-github-hosted-runners-in-your-organization) ·
[agentes de HCP Terraform](https://developer.hashicorp.com/terraform/cloud-docs/agents) ·
[Terraform en Service Catalog](https://docs.aws.amazon.com/servicecatalog/latest/adminguide/getstarted-Terraform.html) ·
[módulo de Atlantis](https://github.com/terraform-aws-modules/terraform-aws-atlantis) ·
[AFT](https://docs.aws.amazon.com/controltower/latest/userguide/aft-overview.html) ·
[Argo CD](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/) ·
[importación masiva](https://developer.hashicorp.com/terraform/language/import/bulk)

**Precios:** AWS Price List API, eu-west-1 ([CodeBuild](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/CodeBuild/current/eu-west-1/index.json) y
equivalentes), consultada el 17 de diciembre de 2026 ·
[runners de GitHub](https://docs.github.com/en/billing/reference/actions-runner-pricing) ·
[CodePipeline](https://aws.amazon.com/codepipeline/pricing/) ·
[cargo a runners self-hosted](https://www.runners.io/blog/does-github-charge-for-self-hosted-runners) (tercero) ·
[HCP Terraform](https://scalr.com/learning-center/hcp-terraform-free-tier-is-being-discontinued-what-you-need-to-know) (tercero)
