/* =====================================================================================
   Reporte de vacaciones - 18 columnas (versión corregida, en dos fases)

   Parámetros (BI Publisher; listas de valores: lov_*.sql y LEEME_parametros_bip.md)
     :P_FECHA_CORTE     Date, OBLIGATORIO. Un solo día: hoy o una fecha anterior.
                        Si viene vacío o es una fecha futura, el reporte no devuelve filas.
     :P_EMPRESA         legal_entity_id = OrganizationId de legalEmployersLov
                        (opcional; admite selección múltiple)
     :P_DIRECCION       Dirección C-LEVEL (hijo directo de Coppel Enterprise en el árbol
                        GCP_MEX_PER_DIRECCION_CLEVEL) o un departamento (opcional; múltiple).
                        Incluye a los empleados de todos los departamentos que dependen de ella.
     :P_DEPARTAMENTO    organization_id de la asignación (opcional; múltiple)
                        Sin Empresa, Dirección ni Departamento = todas las empresas
                        de Grupo Coppel.
     :P_LIMIT           filas por página (opcional; default 500, máximo 200000)
     :P_OFFSET          filas a saltar   (opcional; default 0)

   Reglas de cálculo: ver README.md y conciliacion.md.

   Rendimiento (150 mil empleados): la consulta trabaja en DOS FASES
     Filtros: tres caminos excluyentes (departamento / Dirección / empresa o todo) para usar el
     índice de organization_id; el árbol de Direcciones solo se resuelve si se filtra por
     Dirección y la Dirección de cada fila se busca solo para la página. Corte de página con binds.
     Una asignación por persona con GROUP BY + KEEP (DENSE_RANK LAST) en vez de un segundo
     ordenamiento por persona.
     Fase 1 - PAGINA: solo asignaciones + persona (+ mapa de Direcciones) para elegir los
              empleados de la página. Sin nombres, sin saldos y sin subconsultas por fila.
              Se materializa (hint MATERIALIZE) para que lo demás parta de N filas.
     Fase 2 - Todo lo pesado (nombres, periodo de servicio, organizaciones, saldos y
              ausencias) solo para los empleados de PAGINA, por llaves primarias o por
              PERSON_ID (hints USE_NL para no recorrer completas las tablas ANC_*).
     Ninguna columna de tabla grande se envuelve en funciones (TO_CHAR, UPPER...) en
     condiciones de cruce, para no anular sus índices.
   ===================================================================================== */
WITH PARAMS AS (
    SELECT
        /* CAST explícito: BI Publisher crea los parámetros como texto al pegar el SQL y
           TRUNC(texto) devuelve NUMBER (ORA-00932). Declarar P_FECHA_CORTE como Date. */
        TRUNC(CAST(:P_FECHA_CORTE AS DATE))                                AS corte,
        GREATEST(NVL(TO_NUMBER(:P_OFFSET), 0), 0)                          AS pag_offset,
        LEAST(GREATEST(NVL(TO_NUMBER(:P_LIMIT), 500), 1), 200000)           AS pag_limit,
        /* Árbol de organizaciones de HCM para las Direcciones C-LEVEL */
        CAST('GCP_MEX_PER_DIRECCION_CLEVEL' AS VARCHAR2(60))               AS arbol_org,
        /* Nodo "Coppel Enterprise": las Direcciones C-LEVEL son sus hijos directos */
        CAST('1' AS VARCHAR2(60))                                          AS raiz_org
    FROM dual
    WHERE :P_FECHA_CORTE IS NOT NULL                                   -- fecha obligatoria
      AND TRUNC(CAST(:P_FECHA_CORTE AS DATE)) <= TRUNC(SYSDATE)        -- hoy o anterior
),
ARBOL AS (
    /* Versión activa del árbol de organizaciones a la fecha de corte */
    SELECT tv.tree_code, tv.tree_version_id, p.raiz_org
    FROM fnd_tree_version tv
    CROSS JOIN PARAMS p
    WHERE tv.tree_structure_code = 'PER_ORG_TREE_STRUCTURE'
      AND tv.status = 'ACTIVE'
      AND p.corte BETWEEN NVL(tv.effective_start_date, DATE '1900-01-01')
                      AND NVL(tv.effective_end_date,   DATE '4712-12-31')
      AND (p.arbol_org IS NULL OR tv.tree_code = p.arbol_org)
),
DIR_MAP AS (
    /* Departamento -> su Dirección C-LEVEL. Variante C: SOLO se calcula si se filtra por
       Dirección (el guard con el bind evita resolver ~45 mil filas del árbol en cada consulta).
       r1: departamento con cada ancestro. r2: ese ancestro cuelga de la raíz "Coppel Enterprise". */
    SELECT TO_NUMBER(r1.pk1_value)          AS depto_id,
           TO_NUMBER(r1.ancestor_pk1_value) AS direccion_id
    FROM per_org_tree_node_rf r1
    INNER JOIN ARBOL a
        ON r1.tree_code = a.tree_code
        AND r1.tree_version_id = a.tree_version_id
    INNER JOIN per_org_tree_node_rf r2
        ON r2.tree_structure_code = r1.tree_structure_code
        AND r2.tree_code = r1.tree_code
        AND r2.tree_version_id = r1.tree_version_id
        AND r2.pk1_value = r1.ancestor_pk1_value
        AND r2.ancestor_pk1_value = a.raiz_org
        AND r2.distance = 1
    WHERE r1.tree_structure_code = 'PER_ORG_TREE_STRUCTURE'
      AND COALESCE(:P_DIRECCION, NULL) IS NOT NULL
),
/* Departamentos de la(s) Dirección(es) filtrada(s) (o el propio valor si es un departamento) */
DEPTOS_DIR AS (
    SELECT dm.depto_id AS organization_id FROM DIR_MAP dm WHERE dm.direccion_id IN (:P_DIRECCION)
    UNION
    SELECT hou.organization_id FROM hr_all_organization_units hou WHERE hou.organization_id IN (:P_DIRECCION)
),
/* ============================== FASE 1: PÁGINA ============================== */
/* Asignaciones candidatas por TRES caminos excluyentes (el filtro más específico manda), para
   que Oracle use el índice de organization_id en vez de recorrer toda la empresa con
   (col IN (:P) OR :P IS NULL). */
ASG AS (
    /* (1) Por departamento */
    SELECT es.person_id, es.assignment_id, es.legal_entity_id, es.organization_id, es.period_of_service_id
    FROM per_all_assignments_m es CROSS JOIN PARAMS p
    WHERE COALESCE(:P_DEPARTAMENTO, NULL) IS NOT NULL
      AND es.organization_id IN (:P_DEPARTAMENTO)
      AND es.primary_flag = 'Y' AND es.assignment_type = 'E' AND es.effective_latest_change = 'Y'
      AND p.corte BETWEEN es.effective_start_date AND es.effective_end_date
    UNION ALL
    /* (2) Por Dirección (sin departamento) */
    SELECT es.person_id, es.assignment_id, es.legal_entity_id, es.organization_id, es.period_of_service_id
    FROM per_all_assignments_m es CROSS JOIN PARAMS p
    WHERE COALESCE(:P_DEPARTAMENTO, NULL) IS NULL
      AND COALESCE(:P_DIRECCION, NULL) IS NOT NULL
      AND es.organization_id IN (SELECT d.organization_id FROM DEPTOS_DIR d)
      AND es.primary_flag = 'Y' AND es.assignment_type = 'E' AND es.effective_latest_change = 'Y'
      AND p.corte BETWEEN es.effective_start_date AND es.effective_end_date
    UNION ALL
    /* (3) Solo empresa, o sin filtros */
    SELECT es.person_id, es.assignment_id, es.legal_entity_id, es.organization_id, es.period_of_service_id
    FROM per_all_assignments_m es CROSS JOIN PARAMS p
    WHERE COALESCE(:P_DEPARTAMENTO, NULL) IS NULL
      AND COALESCE(:P_DIRECCION, NULL) IS NULL
      AND es.primary_flag = 'Y' AND es.assignment_type = 'E' AND es.effective_latest_change = 'Y'
      AND p.corte BETWEEN es.effective_start_date AND es.effective_end_date
),
PAGINA_BASE AS (
    SELECT /*+ MATERIALIZE */
           person_id, person_number, legal_entity_id, organization_id,
           period_of_service_id, corte
    FROM (
        SELECT x.*,
               ROW_NUMBER() OVER (ORDER BY x.person_number, x.person_id) AS rn_pagina
        FROM (
            /* Una sola asignación por persona (la del periodo de servicio más reciente) con
               agregación KEEP en lugar de un segundo ordenamiento por persona. */
            SELECT
                es.person_id,
                MAX(papf.person_number)                                                                  AS person_number,
                MAX(es.legal_entity_id) KEEP (DENSE_RANK LAST ORDER BY es.period_of_service_id, es.assignment_id) AS legal_entity_id,
                MAX(es.organization_id) KEEP (DENSE_RANK LAST ORDER BY es.period_of_service_id, es.assignment_id) AS organization_id,
                MAX(es.period_of_service_id)                                                             AS period_of_service_id,
                MAX(p.corte)                                                                             AS corte
            FROM PARAMS p
            INNER JOIN ASG es ON 1 = 1
            INNER JOIN per_all_people_f papf
                ON papf.person_id = es.person_id
                AND p.corte BETWEEN papf.effective_start_date AND papf.effective_end_date
            WHERE (es.legal_entity_id IN (:P_EMPRESA) OR COALESCE(:P_EMPRESA, NULL) IS NULL)
            GROUP BY es.person_id
        ) x
    )
    /* Corte de página con los binds directos: Oracle puede detener el ordenamiento al tener la página */
    WHERE rn_pagina >  GREATEST(NVL(TO_NUMBER(:P_OFFSET), 0), 0)
      AND rn_pagina <= GREATEST(NVL(TO_NUMBER(:P_OFFSET), 0), 0)
                     + LEAST(GREATEST(NVL(TO_NUMBER(:P_LIMIT), 500), 1), 200000)
),
PAGINA AS (
    /* Dirección C-LEVEL solo para las filas de la página (antes: árbol completo siempre) */
    SELECT /*+ MATERIALIZE */
           pb.person_id, pb.person_number, pb.legal_entity_id, pb.organization_id,
           pb.period_of_service_id, pb.corte,
           (SELECT MAX(TO_NUMBER(r1.ancestor_pk1_value))
              FROM per_org_tree_node_rf r1
              INNER JOIN ARBOL a
                  ON r1.tree_code = a.tree_code
                  AND r1.tree_version_id = a.tree_version_id
              INNER JOIN per_org_tree_node_rf r2
                  ON r2.tree_structure_code = r1.tree_structure_code
                  AND r2.tree_code = r1.tree_code
                  AND r2.tree_version_id = r1.tree_version_id
                  AND r2.pk1_value = r1.ancestor_pk1_value
                  AND r2.ancestor_pk1_value = a.raiz_org
                  AND r2.distance = 1
             WHERE r1.tree_structure_code = 'PER_ORG_TREE_STRUCTURE'
               AND r1.pk1_value = TO_CHAR(pb.organization_id)) AS direccion_id
    FROM PAGINA_BASE pb
),
/* ========================= FASE 2: DETALLE DE LA PÁGINA ========================= */
EMPLEADO_BASE AS (
    SELECT /*+ MATERIALIZE LEADING(pg) USE_NL(ppos ppnf) */
        pg.person_id,
        pg.person_number,
        ppos.worker_number,
        ppnf.full_name,
        TO_CHAR(ppos.date_start, 'DD/MM/YYYY')                              AS fecha_ingreso,
        TO_CHAR(NVL(ppos.adjusted_svc_date, ppos.date_start), 'DD/MM/YYYY') AS fecha_antiguedad,
        TRUNC(NVL(ppos.adjusted_svc_date, ppos.date_start))                 AS fecha_svc,
        pg.corte,
        /* Nombres de organización: el ID de la página va del lado del valor, la columna
           organization_id de la vista queda libre de funciones y puede usar su índice. */
        (SELECT MAX(ws.name)
           FROM hr_organization_v ws
          WHERE ws.organization_id = pg.legal_entity_id
            AND ws.classification_code = 'HCM_LEMP'
            AND ws.legislation_code = 'MX'
            AND pg.corte BETWEEN ws.effective_start_date AND ws.effective_end_date) AS empresa,
        (SELECT MAX(o.name)
           FROM hr_organization_v o
          WHERE o.organization_id = pg.direccion_id
            AND pg.corte BETWEEN o.effective_start_date AND o.effective_end_date) AS direccion_clevel,
        (SELECT MAX(org_v.name)
           FROM hr_organization_v org_v
          WHERE org_v.organization_id = pg.organization_id
            AND pg.corte BETWEEN org_v.effective_start_date AND org_v.effective_end_date) AS departamento
    FROM PAGINA pg
    INNER JOIN per_periods_of_service ppos
        ON ppos.period_of_service_id = pg.period_of_service_id
    LEFT JOIN per_person_names_f ppnf
        ON ppnf.person_id = pg.person_id
        AND ppnf.name_type = 'GLOBAL'
        AND pg.corte BETWEEN ppnf.effective_start_date AND ppnf.effective_end_date
),
CICLO AS (
    /* Ciclo de aniversario que contiene la fecha de corte.
       Ej.: antigüedad 14/04/2021, corte 19/11/2026 -> 14/04/2026 a 13/04/2027 */
    SELECT /*+ MATERIALIZE */
        eb.person_id,
        eb.corte,
        ADD_MONTHS(eb.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(eb.corte, eb.fecha_svc) / 12))          AS ciclo_ini,
        ADD_MONTHS(eb.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(eb.corte, eb.fecha_svc) / 12) + 12) - 1 AS ciclo_fin,
        -- Pendientes del año pasado: se cargan en el aniversario y valen 6 meses
        -- (misma regla que resolve-vacation-plan-period.xml -> fechaLimite)
        ADD_MONTHS(eb.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(eb.corte, eb.fecha_svc) / 12) + 6) - 1  AS limite_pendientes
    FROM EMPLEADO_BASE eb
),
PLANES AS (
    /* Planes de vacaciones con su categoría. El orden del CASE importa:
       "Pendientes" y "Adicionales" se evalúan antes que "Antigüedad/Decisión". */
    SELECT /*+ MATERIALIZE */
        absence_plan_id,
        categoria
    FROM (
        SELECT
            plan_tl.absence_plan_id,
            CASE
                WHEN UPPER(plan_tl.name) LIKE '%DIRECTIVO%' THEN 'DIRECTIVO'
                WHEN UPPER(plan_tl.name) LIKE '%PENDIENTE%' THEN 'PENDIENTE'
                WHEN UPPER(plan_tl.name) LIKE '%ADICIONAL%' THEN 'ADICIONAL'
                WHEN UPPER(plan_tl.name) LIKE '%DECISI%'
                  OR UPPER(plan_tl.name) LIKE '%ANTIG%'     THEN 'DECISION'
            END AS categoria
        FROM anc_absence_plans_f_tl plan_tl
        CROSS JOIN PARAMS p
        WHERE plan_tl.language = USERENV('LANG')
          AND p.corte BETWEEN plan_tl.effective_start_date AND plan_tl.effective_end_date
    )
    WHERE categoria IS NOT NULL
),
SALDO_SEL AS (
    /* Una fila por persona y plan: el último accrual_period del ciclo (fila R).
       Acceso por PERSON_ID partiendo de los empleados de la página. */
    SELECT person_id, categoria, end_bal, accrual_period
    FROM (
        SELECT /*+ LEADING(c acc pl) USE_NL(acc) */
            acc.person_id,
            pl.categoria,
            acc.end_bal,
            acc.accrual_period,
            ROW_NUMBER() OVER (PARTITION BY acc.person_id, acc.plan_id
                               ORDER BY acc.accrual_period DESC, acc.last_update_date DESC) AS rn
        FROM CICLO c
        INNER JOIN anc_per_accrual_entries acc
            ON acc.person_id = c.person_id
            AND acc.accrual_period BETWEEN c.ciclo_ini AND c.ciclo_fin
        INNER JOIN PLANES pl
            ON pl.absence_plan_id = acc.plan_id
    )
    WHERE rn = 1
),
SALDO_CAT AS (
    /* Una fila por persona y categoría: END_BAL(R) y fecha de la fila R */
    SELECT person_id, categoria,
           SUM(end_bal)        AS end_bal,
           MAX(accrual_period) AS periodo_r
    FROM SALDO_SEL
    GROUP BY person_id, categoria
),
SALDOS AS (
    SELECT
        person_id,
        SUM(CASE WHEN categoria = 'DECISION'  THEN end_bal ELSE 0 END) AS bal_decision,
        SUM(CASE WHEN categoria = 'DIRECTIVO' THEN end_bal ELSE 0 END) AS bal_directivo,
        SUM(CASE WHEN categoria = 'ADICIONAL' THEN end_bal ELSE 0 END) AS bal_adicionales,
        SUM(CASE WHEN categoria = 'PENDIENTE' THEN end_bal ELSE 0 END) AS bal_pendientes_ant
    FROM SALDO_CAT
    GROUP BY person_id
),
AUS_BASE AS (
    /* Una fila por ausencia. El cruce con plan entries solo sirve para obtener la
       categoría (si una ausencia tiene varias filas, la duración se cuenta una vez).
       Acceso: página -> ausencias por PERSON_ID -> plan entries por PER_ABSENCE_ENTRY_ID. */
    SELECT /*+ LEADING(c abs plan_ent pl) USE_NL(abs plan_ent) */
        abs.per_absence_entry_id,
        abs.person_id,
        abs.start_date,
        abs.duration,
        abs.approval_status_cd,
        c.corte,
        MAX(pl.categoria) AS categoria
    FROM CICLO c
    INNER JOIN anc_per_abs_entries abs
        ON abs.person_id = c.person_id
        AND abs.start_date BETWEEN c.ciclo_ini AND c.ciclo_fin
    INNER JOIN anc_per_abs_plan_entries plan_ent
        ON plan_ent.per_absence_entry_id = abs.per_absence_entry_id
    INNER JOIN PLANES pl
        ON pl.absence_plan_id = plan_ent.absence_plan_id
    WHERE abs.approval_status_cd IN ('APPROVED', 'AWAITING')
      AND NVL(abs.absence_status_cd, 'X') NOT IN ('ORA_WITHDRAWN', 'WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
    GROUP BY
        abs.per_absence_entry_id, abs.person_id, abs.start_date, abs.duration,
        abs.approval_status_cd, c.corte
),
AUS_CLASIF AS (
    SELECT
        a.person_id,
        a.categoria,
        a.duration,
        CASE WHEN a.approval_status_cd = 'APPROVED' AND a.start_date <= a.corte THEN 1 ELSE 0 END AS es_disfrutado,
        CASE WHEN a.approval_status_cd = 'AWAITING'
               OR (a.approval_status_cd = 'APPROVED' AND a.start_date > a.corte) THEN 1 ELSE 0 END AS es_agendado,
        -- Ya descontada en END_BAL(R): solicitud vigente con fecha <= periodo de la fila R
        CASE WHEN a.start_date <= sc.periodo_r THEN 1 ELSE 0 END AS en_fila_r
    FROM AUS_BASE a
    LEFT JOIN SALDO_CAT sc
        ON a.person_id = sc.person_id
        AND a.categoria = sc.categoria
),
AUSENCIAS AS (
    SELECT
        person_id,
        SUM(CASE WHEN es_disfrutado = 1 AND categoria = 'DECISION'  THEN duration ELSE 0 END) AS disf_decision,
        SUM(CASE WHEN es_disfrutado = 1 AND categoria = 'DIRECTIVO' THEN duration ELSE 0 END) AS disf_directivo,
        SUM(CASE WHEN es_disfrutado = 1 AND categoria = 'ADICIONAL' THEN duration ELSE 0 END) AS disf_adicionales,
        SUM(CASE WHEN es_disfrutado = 1 AND categoria = 'PENDIENTE' THEN duration ELSE 0 END) AS disf_pendientes_ant,
        SUM(CASE WHEN en_fila_r     = 1 AND categoria = 'DECISION'  THEN duration ELSE 0 END) AS en_r_decision,
        SUM(CASE WHEN en_fila_r     = 1 AND categoria = 'DIRECTIVO' THEN duration ELSE 0 END) AS en_r_directivo,
        SUM(CASE WHEN en_fila_r     = 1 AND categoria = 'ADICIONAL' THEN duration ELSE 0 END) AS en_r_adicionales,
        SUM(CASE WHEN en_fila_r     = 1 AND categoria = 'PENDIENTE' THEN duration ELSE 0 END) AS en_r_pendientes_ant,
        SUM(CASE WHEN es_agendado   = 1 AND categoria = 'PENDIENTE' THEN duration ELSE 0 END) AS agend_pendientes_ant,
        SUM(CASE WHEN es_agendado   = 1 THEN duration ELSE 0 END)                             AS agendados_total
    FROM AUS_CLASIF
    GROUP BY person_id
),
BRUTOS AS (
    /* Saldo bruto por plan = devengado del ciclo - disfrutado
                            = END_BAL(R) + solicitudes ya descontadas en R - disfrutados
       Pendientes del año pasado: al vencer (corte > limite_pendientes) el remanente se pierde.
       Solo siguen contando las solicitudes hechas a tiempo y aún agendadas, para que el
       Total no quede negativo. */
    SELECT
        eb.person_id,
        NVL(sal.bal_decision, 0)    + NVL(aus.en_r_decision, 0)    - NVL(aus.disf_decision, 0)    AS bruto_decision,
        NVL(sal.bal_directivo, 0)   + NVL(aus.en_r_directivo, 0)   - NVL(aus.disf_directivo, 0)   AS bruto_directivo,
        NVL(sal.bal_adicionales, 0) + NVL(aus.en_r_adicionales, 0) - NVL(aus.disf_adicionales, 0) AS bruto_adicionales,
        CASE WHEN c.corte <= c.limite_pendientes
             THEN NVL(sal.bal_pendientes_ant, 0) + NVL(aus.en_r_pendientes_ant, 0) - NVL(aus.disf_pendientes_ant, 0)
             ELSE NVL(aus.agend_pendientes_ant, 0)
        END                                                                                       AS bruto_pendientes_ant
    FROM EMPLEADO_BASE eb
    LEFT JOIN CICLO c       ON eb.person_id = c.person_id
    LEFT JOIN SALDOS sal    ON eb.person_id = sal.person_id
    LEFT JOIN AUSENCIAS aus ON eb.person_id = aus.person_id
),
REPORTE_FINAL AS (
    SELECT
        eb.worker_number                                    AS "Número de Empleado",
        eb.person_number                                    AS "Número de Persona(Célula)",
        eb.full_name                                        AS "Nombre del Colaborador",
        eb.fecha_ingreso                                    AS "Fecha de Ingreso",
        eb.fecha_antiguedad                                 AS "Fecha de Antigüedad",
        eb.empresa                                          AS "Empresa",
        eb.direccion_clevel                                 AS "Dirección C-LEVEL",
        eb.departamento                                     AS "Departamento",

        b.bruto_decision                                    AS "Días por Decisión",
        b.bruto_directivo                                   AS "Días por Beneficio Directivo",
        b.bruto_adicionales                                 AS "Días Adicionales",
        b.bruto_pendientes_ant                              AS "Días Pendientes del Año Anterior",

        NVL(aus.disf_decision, 0)                           AS "Disfrutados de Días por Decisión",
        NVL(aus.disf_directivo, 0)                          AS "Disfrutados de Días por Beneficio Directivo",
        NVL(aus.disf_adicionales, 0)                        AS "Disfrutados de Días Adicionales",
        NVL(aus.disf_pendientes_ant, 0)                     AS "Disfrutados de Días Pendientes del Año Pasado",

        NVL(aus.agendados_total, 0)                         AS "Días Agendados por Disfrutar",

        -- (bruto Decisión + Directivo + Adicionales + Pendientes) - agendados.
        b.bruto_decision + b.bruto_directivo + b.bruto_adicionales + b.bruto_pendientes_ant
          - NVL(aus.agendados_total, 0)                     AS "Total de Vacaciones Pendientes",

        eb.person_id                                        AS orden_desempate
    FROM EMPLEADO_BASE eb
    INNER JOIN BRUTOS b     ON eb.person_id = b.person_id
    LEFT JOIN AUSENCIAS aus ON eb.person_id = aus.person_id
)
SELECT
    "Número de Empleado",
    "Número de Persona(Célula)",
    "Nombre del Colaborador",
    "Fecha de Ingreso",
    "Fecha de Antigüedad",
    "Empresa",
    "Dirección C-LEVEL",
    "Departamento",
    "Días por Decisión",
    "Días por Beneficio Directivo",
    "Días Adicionales",
    "Días Pendientes del Año Anterior",
    "Disfrutados de Días por Decisión",
    "Disfrutados de Días por Beneficio Directivo",
    "Disfrutados de Días Adicionales",
    "Disfrutados de Días Pendientes del Año Pasado",
    "Días Agendados por Disfrutar",
    "Total de Vacaciones Pendientes"
FROM REPORTE_FINAL
ORDER BY "Número de Empleado" ASC, orden_desempate ASC
