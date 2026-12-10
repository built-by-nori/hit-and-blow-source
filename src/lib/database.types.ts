
export type Json = string | number | boolean | null | { [key: string]: Json | undefined } | Json[]

export type Database = {

  "api": {
          Tables: {
            [_ in never]: never
          }
          Views: {
            [_ in never]: never
          }
          Functions: {
            "api_probe":
{ Args: { "token": string }; Returns: boolean
                           },
"bootstrap":
{ Args: Record<PropertyKey, never>; Returns: Json
                           },
"cancel_setup":
{ Args: { "payload": Json }; Returns: Json
                           },
"cancel_wait":
{ Args: { "payload": Json }; Returns: Json
                           },
"close_rematch":
{ Args: { "payload": Json }; Returns: Json
                           },
"confirm_recovery":
{ Args: { "payload": Json }; Returns: Json
                           },
"create_room":
{ Args: { "payload": Json }; Returns: Json
                           },
"forfeit":
{ Args: { "payload": Json }; Returns: Json
                           },
"get_history":
{ Args: { "payload": Json }; Returns: Json
                           },
"get_match":
{ Args: { "payload": Json }; Returns: Json
                           },
"get_participation":
{ Args: { "payload": Json }; Returns: Json
                           },
"get_result":
{ Args: { "payload": Json }; Returns: Json
                           },
"issue_recovery":
{ Args: { "payload": Json }; Returns: Json
                           },
"join_random":
{ Args: { "payload": Json }; Returns: Json
                           },
"join_room":
{ Args: { "payload": Json }; Returns: Json
                           },
"join_spectator":
{ Args: { "payload": Json }; Returns: Json
                           },
"leave_spectator":
{ Args: { "payload": Json }; Returns: Json
                           },
"my_rank":
{ Args: { "payload": Json }; Returns: Json
                           },
"my_stats":
{ Args: { "payload": Json }; Returns: Json
                           },
"name_dictionary":
{ Args: Record<PropertyKey, never>; Returns: Json
                           },
"preview_name":
{ Args: { "payload": Json }; Returns: Json
                           },
"preview_recovery":
{ Args: { "payload": Json }; Returns: Json
                           },
"public_live_matches":
{ Args: { "payload": Json }; Returns: Json
                           },
"public_rankings":
{ Args: { "payload": Json }; Returns: Json
                           },
"recovery_status":
{ Args: { "payload": Json }; Returns: Json
                           },
"register_name":
{ Args: { "payload": Json }; Returns: Json
                           },
"set_rematch_intent":
{ Args: { "payload": Json }; Returns: Json
                           },
"set_secret":
{ Args: { "payload": Json }; Returns: Json
                           },
"set_watch_continuation":
{ Args: { "payload": Json }; Returns: Json
                           },
"spectator_heartbeat":
{ Args: { "payload": Json }; Returns: Json
                           },
"submit_guess":
{ Args: { "payload": Json }; Returns: Json
                           }
          }
          Enums: {
            "reason_code": "ok"|"invalid_input"|"auth_required"|"registration_required"|"stale_binding"|"forbidden"|"not_found"|"expired"|"stale_state"|"operation_conflict"|"full"|"unavailable"|"rate_limited"|"internal_error"
          }
          CompositeTypes: {
            [_ in never]: never
          }
        }
}

type DatabaseWithoutInternals = Omit<Database, '__InternalSupabase'>

type DefaultSchema = DatabaseWithoutInternals[Extract<keyof Database, "api">]

export type Tables<
  DefaultSchemaTableNameOrOptions extends
    | keyof (DefaultSchema["Tables"] & DefaultSchema["Views"])
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
        DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
      DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])[TableName] extends {
      Row: infer R
    }
    ? R
    : never
  : DefaultSchemaTableNameOrOptions extends keyof (DefaultSchema["Tables"] & DefaultSchema["Views"])
  ? (DefaultSchema["Tables"] & DefaultSchema["Views"])[DefaultSchemaTableNameOrOptions] extends {
      Row: infer R
    }
    ? R
    : never
  : never

export type TablesInsert<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Insert: infer I
    }
    ? I
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
  ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
      Insert: infer I
    }
    ? I
    : never
  : never

export type TablesUpdate<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Update: infer U
    }
    ? U
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
  ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
      Update: infer U
    }
    ? U
    : never
  : never

export type Enums<
  DefaultSchemaEnumNameOrOptions extends
    | keyof DefaultSchema["Enums"]
    | { schema: keyof DatabaseWithoutInternals },
  EnumName extends DefaultSchemaEnumNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"]
    : never = never
> = DefaultSchemaEnumNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"][EnumName]
  : DefaultSchemaEnumNameOrOptions extends keyof DefaultSchema["Enums"]
  ? DefaultSchema["Enums"][DefaultSchemaEnumNameOrOptions]
  : never

export type CompositeTypes<
  PublicCompositeTypeNameOrOptions extends
    | keyof DefaultSchema["CompositeTypes"]
    | { schema: keyof DatabaseWithoutInternals },
  CompositeTypeName extends PublicCompositeTypeNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"]
    : never = never
> = PublicCompositeTypeNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"][CompositeTypeName]
  : PublicCompositeTypeNameOrOptions extends keyof DefaultSchema["CompositeTypes"]
  ? DefaultSchema["CompositeTypes"][PublicCompositeTypeNameOrOptions]
  : never

export const Constants = {
  "api": {
          Enums: {
            "reason_code": ["ok", "invalid_input", "auth_required", "registration_required", "stale_binding", "forbidden", "not_found", "expired", "stale_state", "operation_conflict", "full", "unavailable", "rate_limited", "internal_error"]
          }
        }
} as const
