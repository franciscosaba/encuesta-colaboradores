# Encuesta de percepción y satisfacción de colaboradores · CBSJA

Colegio Bilingüe San Juan de Ávila · Coordinación de Excelencia.

- `index.html`: encuesta pública y módulo administrativo (se abre añadiendo `#admin` a la dirección).
- `supabase/esquema.sql`: tablas, funciones y políticas de seguridad de la base de datos (Supabase).

La clave que aparece en `index.html` es la clave pública de Supabase: puede estar en un sitio público, porque el acceso a los datos lo controlan las políticas de la base de datos. Nunca se deben subir aquí contraseñas ni la clave «service_role» o «secret».
