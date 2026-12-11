-- ============================================================
-- Query 1: Listado de empleados con ausencias
-- Filtros disponibles:
--   :p_manager_id    -> Filtra por Manager (RAMA 1)
--   :p_department_id -> Filtra por Departamento (RAMA 2)
--   :p_mes           -> Mes (1-12)
--   :p_anio          -> Año (ej. 2025)
--   :p_query         -> Búsqueda por nombre o número de empleado (PREFIJO, ver abajo)
--   :p_offset        -> Paginación: inicio
--   :p_limit         -> Paginación: cantidad de registros
--
-- ============================================================
-- OPTIMIZACIÓN (PARTE 14) — sin agregar índices (Fusion SaaS no lo permite),
-- solo reescritura para usar los índices que YA existen:
--
--  14.1  Empalme + "Pendiente" se calculan DESPUÉS de paginar:
--        BASE_DATA (solo columnas base + filtros) -> ROW_NUMBER -> PÁGINA
--        -> recién ahí COLOR_EMPALMADO / NOM_ESTATUS / COLOR_LETRA_PENDIENTE.
--        Antes esas subconsultas corrían para TODOS los empleados en CADA
--        página; ahora solo para las ~:p_limit filas de la página.
--  14.2  Se quita UPPER(approval_status_cd): el código ya viene en MAYÚSCULAS;
--        comparación directa = sargable y no estorba al optimizador.
--  14.3  "Pendiente" usa EXISTS (corta al primer AWAITING) en vez de
--        LEFT JOIN anc_per_abs_entries + SUM(CASE...) + GROUP BY (que solo
--        existía para deshacer la explosión de filas). Se elimina ese GROUP BY.
--  14.5  :p_query usa PREFIJO 'x%' (sargable, usa índice). ⚠️ Es "empieza con",
--        NO "contiene": 'Perez' ya no encuentra 'Juan Perez'. Para volver a
--        "contiene" cambiar  LIKE UPPER(:p_query || '%')  por
--        LIKE UPPER('%' || :p_query || '%')  (pierde el uso de índice).
--
-- Comportamiento del filtro mes/año:
--   - Si :p_mes y :p_anio tienen valor: solo empleados con al menos una
--     ausencia que intersecte ese mes/año. Si alguno es NULL: no aplica.
--   - Los colores de "Pendiente" se calculan sobre TODAS las ausencias del
--     empleado, no solo las del mes/año filtrado.
-- ============================================================

WITH PARAMETROS AS (
    SELECT
        TRUNC(SYSDATE) AS HOY,
        TRIM(:p_query) AS QUERY_RAW,
        UPPER(TRIM(:p_query)) AS QUERY_UPPER,
        CASE
            WHEN :p_mes IS NOT NULL
             AND :p_anio IS NOT NULL
            THEN TO_DATE(
                :p_anio || '-' || LPAD(:p_mes, 2, '0') || '-01',
                'YYYY-MM-DD'
            )
        END AS MES_INICIO,
        CASE
            WHEN :p_mes IS NOT NULL
             AND :p_anio IS NOT NULL
            THEN LAST_DAY(
                TO_DATE(
                    :p_anio || '-' || LPAD(:p_mes, 2, '0') || '-01',
                    'YYYY-MM-DD'
                )
            )
        END AS MES_FIN
    FROM DUAL
),

MANAGER_SCOPE AS (
    SELECT DISTINCT
        h.assignment_id,
        h.person_id,
        h.manager_id
    FROM PER_MANAGER_HRCHY_DN h
    CROSS JOIN PARAMETROS p
    WHERE :p_manager_id IS NOT NULL
      AND p.QUERY_RAW IS NULL
      AND h.manager_id = :p_manager_id
      AND h.manager_level = 1
      AND h.manager_type = 'LINE_MANAGER'
      AND p.HOY BETWEEN h.effective_start_date
                    AND h.effective_end_date

    UNION ALL

    SELECT DISTINCT
        h.assignment_id,
        h.person_id,
        h_direct.manager_id
    FROM PER_MANAGER_HRCHY_DN h
    INNER JOIN PER_MANAGER_HRCHY_DN h_direct
        ON h_direct.assignment_id = h.assignment_id
       AND h_direct.person_id = h.person_id
       AND h_direct.business_group_id = h.business_group_id
       AND h_direct.manager_level = 1
       AND h_direct.manager_type = 'LINE_MANAGER'
    CROSS JOIN PARAMETROS p
    WHERE :p_manager_id IS NOT NULL
      AND p.QUERY_RAW IS NOT NULL
      AND h.manager_id = :p_manager_id
      AND h.manager_level >= 1
      AND h.manager_type = 'LINE_MANAGER'
      AND p.HOY BETWEEN h.effective_start_date
                    AND h.effective_end_date
      AND p.HOY BETWEEN h_direct.effective_start_date
                    AND h_direct.effective_end_date
),

BASE_DATA AS (
    /* RAMA 1: gerente */
    SELECT
        asg.person_id         AS EMPLEADO_ID,
        asg.assignment_id     AS ASSIGNMENT_ID,
        asg.assignment_number AS ASSIGNMENT_NUMBER,
        asg.legal_entity_id   AS LEGAL_ENTITY_ID,
        asg.employee_category AS EMPLOYEE_CATEGORY,
        ppnf.display_name     AS NOMBRE_EMPLEADO,
        pos.worker_number     AS WORKER_NUMBER,
        ms.manager_id         AS MANAGER_ID,
        CAST(NULL AS NUMBER)  AS ORGANIZATION_ID,
        1                     AS BRANCH
    FROM MANAGER_SCOPE ms
    INNER JOIN PER_ALL_ASSIGNMENTS_M asg
        ON asg.assignment_id = ms.assignment_id
       AND asg.person_id = ms.person_id
       AND asg.primary_flag = 'Y'
       AND asg.assignment_type = 'E'
       AND asg.effective_latest_change = 'Y'
    INNER JOIN PER_PERSON_NAMES_F ppnf
        ON ppnf.person_id = asg.person_id
       AND ppnf.name_type = 'GLOBAL'
    LEFT JOIN PER_PERIODS_OF_SERVICE pos
        ON pos.period_of_service_id = asg.period_of_service_id
       AND pos.primary_flag = 'Y'
    CROSS JOIN PARAMETROS p
    WHERE p.HOY BETWEEN asg.effective_start_date
                    AND asg.effective_end_date
      AND p.HOY BETWEEN ppnf.effective_start_date
                    AND ppnf.effective_end_date
      AND (
          p.MES_INICIO IS NULL
          OR EXISTS (
              SELECT 1
              FROM ANC_PER_ABS_ENTRIES abs_f
              WHERE abs_f.person_id = asg.person_id
                AND abs_f.start_date <= p.MES_FIN
                AND abs_f.end_date >= p.MES_INICIO
                /* VALIDACIÓN ESTRICTA COMO EN LA API */
                AND (
                    abs_f.approval_status_cd = 'AWAITING' 
                    OR (abs_f.approval_status_cd = 'APPROVED' AND abs_f.end_date >= p.HOY)
                )
                AND abs_f.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
          )
      )
      AND (
          p.QUERY_RAW IS NULL
          OR pos.worker_number LIKE p.QUERY_RAW || '%'
          OR UPPER(ppnf.first_name) LIKE p.QUERY_UPPER || '%'
          OR UPPER(ppnf.last_name) LIKE p.QUERY_UPPER || '%'
          OR UPPER(ppnf.display_name) LIKE p.QUERY_UPPER || '%'
      )

    UNION ALL

    /* RAMA 2: departamento */
    SELECT
        asg.person_id         AS EMPLEADO_ID,
        asg.assignment_id     AS ASSIGNMENT_ID,
        asg.assignment_number AS ASSIGNMENT_NUMBER,
        asg.legal_entity_id   AS LEGAL_ENTITY_ID,
        asg.employee_category AS EMPLOYEE_CATEGORY,
        ppnf.display_name     AS NOMBRE_EMPLEADO,
        pos.worker_number     AS WORKER_NUMBER,
        CAST(NULL AS NUMBER)  AS MANAGER_ID,
        asg.organization_id   AS ORGANIZATION_ID,
        2                     AS BRANCH
    FROM PER_ALL_ASSIGNMENTS_M asg
    INNER JOIN PER_PERSON_NAMES_F ppnf
        ON ppnf.person_id = asg.person_id
       AND ppnf.name_type = 'GLOBAL'
    LEFT JOIN PER_PERIODS_OF_SERVICE pos
        ON pos.period_of_service_id = asg.period_of_service_id
       AND pos.primary_flag = 'Y'
    CROSS JOIN PARAMETROS p
    WHERE :p_department_id IS NOT NULL
      AND asg.organization_id = :p_department_id
      AND asg.primary_flag = 'Y'
      AND asg.assignment_type = 'E'
      AND asg.effective_latest_change = 'Y'
      AND p.HOY BETWEEN asg.effective_start_date
                    AND asg.effective_end_date
      AND p.HOY BETWEEN ppnf.effective_start_date
                    AND ppnf.effective_end_date
      AND (
          p.MES_INICIO IS NULL
          OR EXISTS (
              SELECT 1
              FROM ANC_PER_ABS_ENTRIES abs_f
              WHERE abs_f.person_id = asg.person_id
                AND abs_f.start_date <= p.MES_FIN
                AND abs_f.end_date >= p.MES_INICIO
                /* VALIDACIÓN ESTRICTA COMO EN LA API */
                AND (
                    abs_f.approval_status_cd = 'AWAITING' 
                    OR (abs_f.approval_status_cd = 'APPROVED' AND abs_f.end_date >= p.HOY)
                )
                AND abs_f.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
          )
      )
      AND (
          p.QUERY_RAW IS NULL
          OR pos.worker_number LIKE p.QUERY_RAW || '%'
          OR UPPER(ppnf.first_name) LIKE p.QUERY_UPPER || '%'
          OR UPPER(ppnf.last_name) LIKE p.QUERY_UPPER || '%'
          OR UPPER(ppnf.display_name) LIKE p.QUERY_UPPER || '%'
      )
),

PAGINA_RAW AS (
    SELECT
        b.EMPLEADO_ID,
        b.ASSIGNMENT_ID,
        b.ASSIGNMENT_NUMBER,
        b.LEGAL_ENTITY_ID,
        b.EMPLOYEE_CATEGORY,
        b.NOMBRE_EMPLEADO,
        b.WORKER_NUMBER,
        b.MANAGER_ID,
        b.ORGANIZATION_ID,
        b.BRANCH
    FROM BASE_DATA b
    ORDER BY
        b.NOMBRE_EMPLEADO,
        b.EMPLEADO_ID,
        b.BRANCH
    OFFSET :p_offset ROWS
    FETCH NEXT :p_limit ROWS ONLY
),

PAGINADOS AS (
    SELECT
        pr.*,
        :p_offset + ROW_NUMBER() OVER (
            ORDER BY
                pr.NOMBRE_EMPLEADO,
                pr.EMPLEADO_ID,
                pr.BRANCH
        ) AS RN
    FROM PAGINA_RAW pr
)

SELECT
    t.RN,
    t.EMPLEADO_ID,
    t.ASSIGNMENT_ID,
    t.ASSIGNMENT_NUMBER,
    t.LEGAL_ENTITY_ID,
    t.NOMBRE_EMPLEADO,
    t.WORKER_NUMBER,
    t.EMPLOYEE_CATEGORY,

    CASE
        WHEN estatus_ausencia.TIENE_PENDIENTE = 1 THEN '#FFFF00' 
        WHEN estatus_ausencia.TIENE_AUTORIZADO = 1 AND p.MES_INICIO IS NOT NULL THEN '#C8E6C9' 
        ELSE ''
    END AS COLOR_LETRA_PENDIENTE,

    CASE
        WHEN estatus_ausencia.TIENE_PENDIENTE = 1 THEN 'Pendiente'
        WHEN estatus_ausencia.TIENE_AUTORIZADO = 1 AND p.MES_INICIO IS NOT NULL THEN 'Autorizada'
        ELSE ''
    END AS NOM_ESTATUS,

    CASE
        WHEN t.BRANCH = 1
         AND EXISTS (
            SELECT 1
            FROM ANC_PER_ABS_ENTRIES a1
            WHERE a1.person_id = t.EMPLEADO_ID
              AND (a1.approval_status_cd = 'AWAITING' OR (a1.approval_status_cd = 'APPROVED' AND a1.end_date >= p.HOY))
              AND a1.absence_status_cd NOT IN ('WITHDRAWN',  'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
              AND (p.MES_INICIO IS NULL OR (a1.start_date <= p.MES_FIN AND a1.end_date >= p.MES_INICIO))
              AND EXISTS (
                  SELECT 1
                  FROM PER_MANAGER_HRCHY_DN equipo
                  INNER JOIN ANC_PER_ABS_ENTRIES a2
                      ON a2.person_id = equipo.person_id
                     AND (a2.approval_status_cd = 'AWAITING' OR (a2.approval_status_cd = 'APPROVED' AND a2.end_date >= p.HOY))
                     AND a2.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
                     AND a2.start_date <= a1.end_date
                     AND a2.end_date >= a1.start_date
                  WHERE equipo.manager_id = t.MANAGER_ID
                    AND equipo.manager_level = 1
                    AND equipo.manager_type = 'LINE_MANAGER'
                    AND equipo.person_id <> t.EMPLEADO_ID
                    AND TRUNC(SYSDATE) BETWEEN equipo.effective_start_date AND equipo.effective_end_date
              )
         )
        THEN '#FF7043'

        WHEN t.BRANCH = 2
         AND EXISTS (
            SELECT 1
            FROM ANC_PER_ABS_ENTRIES a1
            WHERE a1.person_id = t.EMPLEADO_ID
              AND (a1.approval_status_cd = 'AWAITING' OR (a1.approval_status_cd = 'APPROVED' AND a1.end_date >= p.HOY))
              AND a1.absence_status_cd NOT IN ('WITHDRAWN',  'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
              AND (p.MES_INICIO IS NULL OR (a1.start_date <= p.MES_FIN AND a1.end_date >= p.MES_INICIO))
              AND EXISTS (
                  SELECT 1
                  FROM PER_ALL_ASSIGNMENTS_M asg2
                  INNER JOIN ANC_PER_ABS_ENTRIES a2
                      ON a2.person_id = asg2.person_id
                     AND (a2.approval_status_cd = 'AWAITING' OR (a2.approval_status_cd = 'APPROVED' AND a2.end_date >= p.HOY))
                     AND a2.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN','CANCELED', 'DENIED', 'SAVED')
                     AND a2.start_date <= a1.end_date
                     AND a2.end_date >= a1.start_date
                  WHERE asg2.organization_id = t.ORGANIZATION_ID
                    AND asg2.person_id <> t.EMPLEADO_ID
                    AND asg2.primary_flag = 'Y'
                    AND asg2.assignment_type = 'E'
                    AND asg2.effective_latest_change = 'Y'
                    AND TRUNC(SYSDATE) BETWEEN asg2.effective_start_date AND asg2.effective_end_date
              )
         )
        THEN '#FF7043'

        ELSE
            CASE
                WHEN t.BRANCH = 2 THEN ''
                ELSE NULL
            END
    END AS COLOR_EMPALMADO

FROM PAGINADOS t
CROSS JOIN PARAMETROS p 

OUTER APPLY (
    SELECT
        MAX(CASE WHEN ap.approval_status_cd = 'AWAITING' THEN 1 ELSE 0 END) AS TIENE_PENDIENTE,
        MAX(CASE WHEN ap.approval_status_cd = 'APPROVED' 
                     AND NOT EXISTS (
                        /* Filtrar las ausencias APPROVED fantasma que fueron retiradas */
                        SELECT 1 FROM ANC_PER_ABS_ENTRIES cancelada
                        WHERE cancelada.person_id = ap.person_id
                          AND cancelada.start_date = ap.start_date
                          AND cancelada.absence_status_cd IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED')
                     )
                 THEN 1 ELSE 0 END) AS TIENE_AUTORIZADO
    FROM ANC_PER_ABS_ENTRIES ap
    WHERE ap.person_id = t.EMPLEADO_ID
      AND (
          ap.approval_status_cd = 'AWAITING'
          OR (ap.approval_status_cd = 'APPROVED' AND p.MES_INICIO IS NOT NULL AND ap.end_date >= p.HOY) /* Se ignora si ya pasó (Completed) */
      )
      AND ap.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
      AND (p.MES_INICIO IS NULL OR (ap.start_date <= p.MES_FIN AND ap.end_date >= p.MES_INICIO))
) estatus_ausencia

ORDER BY t.RN