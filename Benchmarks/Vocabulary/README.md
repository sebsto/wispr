# Vocabulary benchmark

Measures how well each model spells technical terms and brand names, with and
without the custom-vocabulary corrector. The sentences and the terms they
contain are in `prompts.json`.

## Record

Make one folder per speaker. The folder name labels the voice in the report,
so put the accent in it, for example `sebastien-fr-native` or `alex-en-us`.

Save one file per sentence, named after the sentence ID:

```
wispr-vocab/
  sebastien-fr-native/
    en-01.m4a
    ...
    fr-01.m4a
    ...
```

M4A, MP3, WAV, AIFF and CAF all work. Voice Memos or QuickTime is fine.

- Read each sentence once, at your normal speed.
- Leave half a second of silence before and after.
- Say terms the way you would in a meeting. In the French sentences, say
  them the French way.
- A speaker can record only one language. Missing files are skipped.

Sentences ending in `c1` to `c4` have no terms. They check that the corrector
leaves ordinary words alone, for example "swift" in `en-c3`.

### English

| File | Say this |
|---|---|
| `en-01` | I store the build artifacts in Amazon S3 and serve them through CloudFront. |
| `en-02` | The Lambda function writes each order to a DynamoDB table. |
| `en-03` | We moved the API from EC2 to Fargate last month. |
| `en-04` | Our Kubernetes cluster runs on Amazon EKS with Graviton instances. |
| `en-05` | Set an alarm in CloudWatch when the error rate goes above the limit. |
| `en-06` | The whole stack is deployed with CloudFormation, not Terraform. |
| `en-07` | Give the role read access in IAM before you call Bedrock. |
| `en-08` | We trained the model on SageMaker and exported it to PyTorch. |
| `en-09` | Route 53 points the domain to the API Gateway endpoint. |
| `en-10` | The data lands in Kinesis and then goes to Redshift every hour. |
| `en-11` | EventBridge starts a Step Functions workflow for every new user. |
| `en-12` | Users sign in with Cognito and the app talks to AppSync. |
| `en-13` | The database is Aurora PostgreSQL with a Redis cache in front. |
| `en-14` | Run kubectl get pods to check the deployment. |
| `en-15` | I wrote the client in Swift with the Soto SDK and built it in Xcode. |
| `en-16` | The pipeline runs on GitHub Actions and pushes a Docker image to ECR. |
| `en-17` | Amazon Q Developer and Kiro both helped me write the tests. |
| `en-18` | The app uses WhisperKit and Parakeet for speech recognition. |
| `en-19` | Send the config as JSON, not YAML, and sign requests with OAuth. |
| `en-20` | SQS queues the jobs and SNS sends the alerts. |
| `en-c1` | Can you send me the meeting notes before lunch tomorrow? |
| `en-c2` | We watched the clouds from the bridge after the event. |
| `en-c3` | My son asked for a swift answer, so I kept it short. |
| `en-c4` | Please turn off the lights and lock the door when you leave. |

### French

| File | Say this |
|---|---|
| `fr-01` | Je stocke les fichiers dans Amazon S3 et je les sers avec CloudFront. |
| `fr-02` | La fonction Lambda enregistre chaque commande dans une table DynamoDB. |
| `fr-03` | On a migré l'API d'EC2 vers Fargate le mois dernier. |
| `fr-04` | Notre cluster Kubernetes tourne sur Amazon EKS avec des instances Graviton. |
| `fr-05` | Crée une alarme dans CloudWatch quand le taux d'erreur dépasse le seuil. |
| `fr-06` | Toute l'infrastructure est déployée avec CloudFormation, pas avec Terraform. |
| `fr-07` | Donne au rôle un accès en lecture dans IAM avant d'appeler Bedrock. |
| `fr-08` | On a entraîné le modèle sur SageMaker puis on l'a exporté vers PyTorch. |
| `fr-09` | Route 53 envoie le domaine vers le point d'accès API Gateway. |
| `fr-10` | Les données arrivent dans Kinesis puis partent vers Redshift toutes les heures. |
| `fr-11` | EventBridge lance un workflow Step Functions pour chaque nouvel utilisateur. |
| `fr-12` | Les utilisateurs se connectent avec Cognito et l'application parle à AppSync. |
| `fr-13` | La base de données est Aurora PostgreSQL avec un cache Redis devant. |
| `fr-14` | Lance kubectl get pods pour vérifier le déploiement. |
| `fr-15` | J'ai écrit le client en Swift avec le SDK Soto et je l'ai compilé dans Xcode. |
| `fr-16` | Le pipeline tourne sur GitHub Actions et pousse une image Docker vers ECR. |
| `fr-17` | Amazon Q Developer et Kiro m'ont aidé à écrire les tests. |
| `fr-18` | L'application utilise WhisperKit et Parakeet pour la reconnaissance vocale. |
| `fr-19` | Envoie la configuration en JSON, pas en YAML, et signe les requêtes avec OAuth. |
| `fr-20` | SQS met les tâches en file d'attente et SNS envoie les alertes. |
| `fr-c1` | Tu peux m'envoyer le compte rendu de la réunion avant midi demain ? |
| `fr-c2` | On a regardé les nuages depuis le pont après le concert. |
| `fr-c3` | Il fait beau, alors on va se promener au bord du lac. |
| `fr-c4` | Éteins la lumière et ferme la porte à clé en partant. |

## Run

```
WISPR_VOCAB_DATASET=~/wispr-vocab swift test --filter VocabularyBenchmarkTests
```

By default every downloaded model runs. To pick models, and download any that
are missing:

```
WISPR_VOCAB_DATASET=~/wispr-vocab WISPR_VOCAB_MODELS=large-v3-turbo,parakeet-v3,qwen3-asr-0.6b \
  swift test --filter VocabularyBenchmarkTests
```

The report is written to `<dataset>/results/<timestamp>.md`, with the raw
results next to it as JSON.

## What the numbers mean

| Column | Meaning |
|---|---|
| Terms exact | Terms spelled exactly right, case included |
| Terms any case | Terms found when case is ignored |
| False insertions | Terms in the output that the speaker did not say |
| WER | Word error rate of the whole sentence, case ignored |
| Avg transcribe | Mean time to transcribe one recording |
