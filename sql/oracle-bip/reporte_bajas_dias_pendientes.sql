/* =====================================================================================
   Reporte de bajas - Días de vacaciones pendientes por pagar (versión corregida)

   Parámetros (BI Publisher)
     :p_worker_number   Número de colaborador (opcional). Se acepta el número de empleado
                        (worker_number) o el person_number: en altas HCM son distintos (100…).
     :p_start_date      Date, baja desde (opcional, puede ir sola)
     :p_end_date        Date, baja hasta (opcional, puede ir sola)
     :p_limit           filas por página (opcional, default 100, máximo 500000)
     :p_offset          filas a saltar   (opcional, default 0)
     Declarar las fechas como tipo Date en BI Publisher.

   Reglas
     - Una fila por persona: su ÚLTIMO periodo de servicio, y solo si está terminado con
       fecha de baja hoy o anterior. Un recontratado que hoy está activo no aparece.
     - Solo planes de vacaciones (Decisión/Antigüedad, Directivo, Adicionales,
       Pendientes del año pasado), con la misma clasificación del reporte de 18 columnas.
     - Saldo = END_BAL de la fila de acumulación que cubre la fecha de baja (la primera con
       ACCRUAL_PERIOD >= baja, si no hay, la última anterior), dentro del periodo de servicio
       y nunca de un año posterior al de la baja. Sin fila válida el saldo es 0.
     - Al procesar la baja Oracle cierra la acumulación en la fecha de baja, ese END_BAL
       ya es el saldo final y no descuenta solicitudes posteriores (aunque sigan vigentes).
       Solo si la fila usada es posterior a la baja (baja aún no procesada) se devuelven
       las solicitudes vigentes con inicio entre la baja y esa fila.
     - Pendientes del año pasado: si la baja es posterior al vencimiento (aniversario +
       6 meses - 1 día), ese plan cuenta 0.
     - No incluye vacaciones proporcionales ni prima vacacional (las calcula nómina).
     - Región = ATTRIBUTE1 (campo personalizado) de la ubicación de la asignación.

   Rendimiento: dos fases, como el reporte de 18 columnas. Fase 1 elige la página con
   columnas ligeras, fase 2 calcula nombres, saldos y ausencias solo para esa página.
   ===================================================================================== */
WITH PARAMS AS (
    SELECT
        TRUNC(CAST(:p_start_date AS DATE))                                 AS f_ini,
        TRUNC(CAST(:p_end_date   AS DATE))                                 AS f_fin,
        GREATEST(NVL(TO_NUMBER(:p_offset), 0), 0)                          AS pag_offset,
        LEAST(GREATEST(NVL(TO_NUMBER(:p_limit), 100), 1), 500000)          AS pag_limit
    FROM dual
),
/* ============================== FASE 1: PÁGINA ============================== */
/* Rendimiento: antes se numeraban (ROW_NUMBER) TODOS los periodos de servicio de todas las
   personas para quedarse con el último, y el número se filtraba con OR sobre dos columnas.
   Ahora hay dos caminos excluyentes:
     - Con número o con rango de fechas: se filtra primero (persona buscada o bajas del rango) y el
       "último periodo" se valida con una agregación solo de esas personas (CTE ULTIMO). ~2 s.
     - Sin ningún filtro: un solo recorrido con ROW_NUMBER (el cálculo original); filtrar primero
       aquí obliga a leer la tabla dos veces y es más lento.
   Las fechas se comparan sin TRUNC sobre la columna. */
PERSONA AS (
    /* Solo si se busca un número: número de empleado (worker_number) o person_number */
    SELECT s.person_id FROM per_periods_of_service s
    WHERE :p_worker_number IS NOT NULL AND s.worker_number = :p_worker_number
    UNION
    SELECT pp.person_id FROM per_all_people_f pp
    WHERE :p_worker_number IS NOT NULL AND pp.person_number = :p_worker_number
),
CANDIDATOS AS (
    /* (a) Con número: periodos terminados de esa(s) persona(s) */
    SELECT s.person_id, s.period_of_service_id, s.date_start, s.adjusted_svc_date,
           s.actual_termination_date, s.worker_number
    FROM per_periods_of_service s
    CROSS JOIN PARAMS p
    WHERE :p_worker_number IS NOT NULL
      AND s.person_id IN (SELECT person_id FROM PERSONA)
      AND s.actual_termination_date <  TRUNC(SYSDATE) + 1
      AND (p.f_ini IS NULL OR s.actual_termination_date >= p.f_ini)
      AND (p.f_fin IS NULL OR s.actual_termination_date <  p.f_fin + 1)
    UNION ALL
    /* (b) Sin número y con rango de fechas: periodos con baja en el rango */
    SELECT s.person_id, s.period_of_service_id, s.date_start, s.adjusted_svc_date,
           s.actual_termination_date, s.worker_number
    FROM per_periods_of_service s
    CROSS JOIN PARAMS p
    WHERE :p_worker_number IS NULL
      AND (p.f_ini IS NOT NULL OR p.f_fin IS NOT NULL)
      AND s.actual_termination_date <  TRUNC(SYSDATE) + 1
      AND (p.f_ini IS NULL OR s.actual_termination_date >= p.f_ini)
      AND (p.f_fin IS NULL OR s.actual_termination_date <  p.f_fin + 1)
),
/* Último periodo de servicio de cada persona candidata: UNA agregación por persona unida por
   igualdad (hash join). Un NOT EXISTS con ">"/OR se evaluaba fila por fila y sin filtros
   (todas las bajas históricas) tardaba más que antes. */
ULTIMO AS (
    SELECT s.person_id,
           MAX(s.period_of_service_id) KEEP (DENSE_RANK LAST ORDER BY s.date_start, s.period_of_service_id) AS ult_pos_id
    FROM per_periods_of_service s
    WHERE s.person_id IN (SELECT c.person_id FROM CANDIDATOS c)
    GROUP BY s.person_id
),
PAGINA AS (
    SELECT /*+ MATERIALIZE */
           person_id, period_of_service_id, date_start, fecha_svc, fecha_baja, num_empleado, rn_pagina
    FROM (
        SELECT u.*,
               ROW_NUMBER() OVER (ORDER BY u.fecha_baja DESC, u.num_empleado, u.person_id) AS rn_pagina
        FROM (
            SELECT
                c.person_id,
                c.period_of_service_id,
                TRUNC(c.date_start)                              AS date_start,
                TRUNC(NVL(c.adjusted_svc_date, c.date_start))    AS fecha_svc,
                TRUNC(c.actual_termination_date)                 AS fecha_baja,
                NVL(c.worker_number, papf.person_number)         AS num_empleado
            FROM CANDIDATOS c
            /* Solo si es su último periodo de servicio (un recontratado activo no aparece) */
            INNER JOIN ULTIMO ul
                ON ul.person_id  = c.person_id
               AND ul.ult_pos_id = c.period_of_service_id
            INNER JOIN per_all_people_f papf
                ON papf.person_id = c.person_id
                AND TRUNC(c.actual_termination_date) BETWEEN papf.effective_start_date AND papf.effective_end_date
            UNION ALL
            /* Sin ningún filtro: último periodo de cada persona en un solo recorrido */
            SELECT
                ppos.person_id,
                ppos.period_of_service_id,
                TRUNC(ppos.date_start)                                 AS date_start,
                TRUNC(NVL(ppos.adjusted_svc_date, ppos.date_start))    AS fecha_svc,
                TRUNC(ppos.actual_termination_date)                    AS fecha_baja,
                NVL(ppos.worker_number, papf.person_number)            AS num_empleado
            FROM PARAMS p
            CROSS JOIN (
                SELECT s.*,
                       ROW_NUMBER() OVER (PARTITION BY s.person_id
                                          ORDER BY s.date_start DESC, s.period_of_service_id DESC) AS rn_periodo
                FROM per_periods_of_service s
                /* Binds directos: con número o fechas este recorrido ni se ejecuta */
                WHERE :p_worker_number IS NULL AND :p_start_date IS NULL AND :p_end_date IS NULL
            ) ppos
            INNER JOIN per_all_people_f papf
                ON papf.person_id = ppos.person_id
                AND TRUNC(ppos.actual_termination_date) BETWEEN papf.effective_start_date AND papf.effective_end_date
            WHERE :p_worker_number IS NULL
              AND p.f_ini IS NULL AND p.f_fin IS NULL
              AND ppos.rn_periodo = 1
              AND ppos.actual_termination_date < TRUNC(SYSDATE) + 1
        ) u
    )
    CROSS JOIN PARAMS p
    WHERE rn_pagina >  p.pag_offset
      AND rn_pagina <= p.pag_offset + p.pag_limit
),
/* ========================= FASE 2: DETALLE DE LA PÁGINA ========================= */
EMPLEADO_BASE AS (
    SELECT /*+ MATERIALIZE LEADING(pg) USE_NL(papf ppnf) */
        pg.person_id,
        pg.period_of_service_id,
        pg.date_start,
        pg.fecha_baja,
        pg.rn_pagina,
        pg.num_empleado,
        ppnf.full_name,
        /* Ciclo de aniversario que contiene la fecha de baja */
        ADD_MONTHS(pg.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(pg.fecha_baja, pg.fecha_svc) / 12))         AS ciclo_ini,
        ADD_MONTHS(pg.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(pg.fecha_baja, pg.fecha_svc) / 12) + 6) - 1 AS limite_pendientes
    FROM PAGINA pg
    INNER JOIN per_all_people_f papf
        ON papf.person_id = pg.person_id
        AND pg.fecha_baja BETWEEN papf.effective_start_date AND papf.effective_end_date
    LEFT JOIN per_person_names_f ppnf
        ON ppnf.person_id = pg.person_id
        AND ppnf.name_type = 'GLOBAL'
        AND pg.fecha_baja BETWEEN ppnf.effective_start_date AND ppnf.effective_end_date
),
PLANES AS (
    /* Misma clasificación que reporte_vacaciones_18_columnas.sql */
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
            END AS categoria,
            ROW_NUMBER() OVER (PARTITION BY plan_tl.absence_plan_id
                               ORDER BY plan_tl.effective_end_date DESC) AS rn
        FROM anc_absence_plans_f_tl plan_tl
        WHERE plan_tl.language = USERENV('LANG')
    )
    WHERE categoria IS NOT NULL
      AND rn = 1
),
SALDO_SEL AS (
    /* Una fila por persona y plan: la fila de acumulación que cubre la fecha de baja */
    SELECT person_id, categoria, end_bal, accrual_period
    FROM (
        SELECT /*+ LEADING(eb acc pl) USE_NL(acc) */
            acc.person_id,
            pl.categoria,
            acc.end_bal,
            acc.accrual_period,
            ROW_NUMBER() OVER (
                PARTITION BY acc.person_id, acc.plan_id
                ORDER BY CASE WHEN acc.accrual_period >= eb.fecha_baja THEN 0 ELSE 1 END,
                         CASE WHEN acc.accrual_period >= eb.fecha_baja THEN acc.accrual_period END ASC,
                         acc.accrual_period DESC,
                         acc.last_update_date DESC) AS rn
        FROM EMPLEADO_BASE eb
        INNER JOIN anc_per_accrual_entries acc
            ON acc.person_id = eb.person_id
            AND acc.accrual_period >= eb.date_start
            /* Solo filas del año de la baja o anteriores. Filas de años posteriores
               (ej. 31/12/2026 y 31/12/2027 de bajas de ene-mar 2025) las generó el
               recálculo de la regla nueva de pendientes sin respetar la baja: no valen. */
            AND acc.accrual_period <= ADD_MONTHS(TRUNC(eb.fecha_baja, 'YYYY'), 12) - 1
        INNER JOIN PLANES pl
            ON pl.absence_plan_id = acc.plan_id
    )
    WHERE rn = 1
),
SALDO_CAT AS (
    /* Una fila por persona y categoría: END_BAL y fecha de la fila usada */
    SELECT person_id, categoria,
           SUM(end_bal)        AS end_bal,
           MAX(accrual_period) AS periodo_r
    FROM SALDO_SEL
    GROUP BY person_id, categoria
),
REINTEGRO AS (
    /* END_BAL de una fila descuenta las solicitudes con inicio <= ACCRUAL_PERIOD de esa
       fila (misma regla que en_fila_r del reporte de 18 columnas). Se devuelven solo las
       que inician DESPUÉS de la baja y que esa fila sí descontó (inicio <= periodo_r).
       Cuando Oracle ya cerró la acumulación en la fecha de baja (periodo_r = baja), no se
       devuelve nada: las solicitudes posteriores nunca se descontaron.
       Una fila por ausencia (plan entries tiene una fila por día). */
    SELECT a.person_id, a.categoria, SUM(a.duration) AS dias
    FROM (
        SELECT /*+ LEADING(eb abs plan_ent pl) USE_NL(abs plan_ent) */
            abs.per_absence_entry_id,
            abs.person_id,
            abs.start_date,
            abs.duration,
            MAX(pl.categoria) AS categoria
        FROM EMPLEADO_BASE eb
        INNER JOIN anc_per_abs_entries abs
            ON abs.person_id = eb.person_id
            AND abs.start_date > eb.fecha_baja
        INNER JOIN anc_per_abs_plan_entries plan_ent
            ON plan_ent.per_absence_entry_id = abs.per_absence_entry_id
        INNER JOIN PLANES pl
            ON pl.absence_plan_id = plan_ent.absence_plan_id
        WHERE abs.approval_status_cd IN ('APPROVED', 'AWAITING')
          AND NVL(abs.absence_status_cd, 'X') NOT IN ('ORA_WITHDRAWN', 'WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
        GROUP BY abs.per_absence_entry_id, abs.person_id, abs.start_date, abs.duration
    ) a
    INNER JOIN SALDO_CAT sc
        ON sc.person_id = a.person_id
        AND sc.categoria = a.categoria
        AND a.start_date <= sc.periodo_r
    GROUP BY a.person_id, a.categoria
),
DIAS AS (
    SELECT
        eb.person_id,
        SUM(CASE
                WHEN x.categoria = 'PENDIENTE' AND eb.fecha_baja > eb.limite_pendientes THEN 0
                ELSE x.dias
            END) AS dias_pendientes
    FROM EMPLEADO_BASE eb
    INNER JOIN (
        SELECT person_id, categoria, end_bal AS dias FROM SALDO_CAT
        UNION ALL
        SELECT person_id, categoria, dias           FROM REINTEGRO
    ) x
        ON x.person_id = eb.person_id
    GROUP BY eb.person_id
),
REPORTE_FINAL AS (
    SELECT /*+ LEADING(eb) USE_NL(paam pos_tl org_tl loc) */
        eb.num_empleado                                     AS "Número del Colaborador",
        eb.full_name                                        AS "Nombre del Colaborador",
        NVL(d.dias_pendientes, 0)                           AS "Días de Vacaciones Pendientes",
        pos_tl.name                                         AS "Posición",
        org_tl.name                                         AS "Departamento",
        loc.attribute1                                      AS "Región",
        TO_CHAR(eb.fecha_baja, 'dd/mm/yyyy')                AS "Fecha de Baja del Colaborador",
        eb.rn_pagina                                        AS orden
    FROM EMPLEADO_BASE eb
    LEFT JOIN DIAS d
        ON d.person_id = eb.person_id
    /* Asignación principal vigente el día de la baja, del mismo periodo de servicio */
    LEFT JOIN per_all_assignments_m paam
        ON paam.person_id = eb.person_id
        AND paam.period_of_service_id = eb.period_of_service_id
        AND paam.primary_flag = 'Y'
        AND paam.assignment_type = 'E'
        AND paam.effective_latest_change = 'Y'
        AND eb.fecha_baja BETWEEN paam.effective_start_date AND paam.effective_end_date
    LEFT JOIN hr_all_positions_f_tl pos_tl
        ON pos_tl.position_id = paam.position_id
        AND pos_tl.language = USERENV('LANG')
        AND eb.fecha_baja BETWEEN pos_tl.effective_start_date AND pos_tl.effective_end_date
    LEFT JOIN hr_organization_units_f_tl org_tl
        ON org_tl.organization_id = paam.organization_id
        AND org_tl.language = USERENV('LANG')
        AND eb.fecha_baja BETWEEN org_tl.effective_start_date AND org_tl.effective_end_date
    /* Región: campo personalizado ATTRIBUTE1 de la ubicación (ej. "07 - MONTERREY").
       Si esta vista no existe en su instancia, usar la tabla que indique diag_B3. */
    LEFT JOIN hr_locations_all_f_vl loc
        ON loc.location_id = paam.location_id
        AND eb.fecha_baja BETWEEN loc.effective_start_date AND loc.effective_end_date
)
SELECT
    "Número del Colaborador",
    "Nombre del Colaborador",
    "Días de Vacaciones Pendientes",
    "Posición",
    "Departamento",
    "Región",
    "Fecha de Baja del Colaborador"
FROM REPORTE_FINAL
ORDER BY orden
