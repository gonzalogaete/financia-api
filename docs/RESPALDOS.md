# Respaldos de PROD

PROD guarda la información real de los usuarios. El plan Free de Supabase no permite volver a un
punto en el tiempo, así que hay un respaldo semanal propio (`.github/workflows/respaldo.yml`).

## Cómo funciona

- **Cuándo:** todos los domingos (04:23 hora de Chile, aprox.), o a mano desde Actions →
  respaldo-prod → Run workflow (por ejemplo, antes de una migración riesgosa).
- **Qué guarda:** `roles.sql`, `schema.sql` y `data.sql` de `supabase db dump`, que incluyen los
  usuarios de Auth.
- **Cifrado:** AES-256 con `gpg` y la clave `BACKUP_PASSPHRASE`. En el runner no queda nada sin
  cifrar.
- **Dónde:** artifact privado del repo, que se guarda 90 días (unos 13 respaldos).
- **Costo:** USD 0 (minutos y almacenamiento de Actions dentro del plan gratuito).

## Configuración (una vez)

En GitHub → financia-api → Settings → Secrets and variables → Actions → New repository secret:

1. **`PROD_DB_URL`**: Supabase → proyecto de prod → **Connect** → **Session pooler**. Copia la URI
   (`postgresql://postgres.lityigwgckenirueblao:[YOUR-PASSWORD]@aws-…pooler.supabase.com:5432/postgres`)
   y reemplaza `[YOUR-PASSWORD]` por la clave de la base. Debe ser el *pooler* porque los runners
   de GitHub no tienen IPv6.
2. **`BACKUP_PASSPHRASE`**: una frase larga (20 caracteres o más) que **solo tú** guardas, por
   ejemplo en tu gestor de contraseñas. **Sin ella los respaldos no se pueden abrir.**

Después, corre el workflow a mano una vez para comprobar que funciona.

## Restaurar

Se restaura primero en un proyecto de prueba (dev o uno nuevo), nunca directo sobre prod sin
revisar.

```bash
gh run download <run-id> -R gonzalogaete/financia-api   # o descarga el artifact desde Actions
gpg -d financia-prod-AAAA-MM-DD.tar.gz.gpg > respaldo.tar.gz   # pide la BACKUP_PASSPHRASE
mkdir respaldo && tar -xzf respaldo.tar.gz -C respaldo

psql --single-transaction --variable ON_ERROR_STOP=1 \
  --file respaldo/roles.sql --file respaldo/schema.sql \
  --command 'SET session_replication_role = replica' \
  --file respaldo/data.sql \
  --dbname "<URI del proyecto destino>"
```

Al terminar, borra los archivos descifrados (`respaldo/`, `respaldo.tar.gz`).
